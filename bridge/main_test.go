package main

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The protocol smoke: the daemon's bytes, ids and refusal mapping, proven on
// any machine against the null register file. The register *semantics* are
// the fabric's — proven by the cocotb testbenches (rtl/Makefile) and on the
// board by the attended board check; nothing here claims to simulate them.

func newNullEngine() *engine {
	return newEngine(&memRegs{words: make([]uint32, mapBytes/4), null: true})
}

// minimalImage hand-builds the smallest legal wire-v1 image: one boolean
// field, no symbols, one outcome, one row with no comparators — 34 bytes,
// mirroring the Wire.encode_image layout (header 14, entries 16, rows
// 4 + 12*n).
func minimalImage() []byte {
	img := make([]byte, 0, 50)
	img = append(img, 'A', 'P', 'T', 'I') // magic
	img = append(img, 1)                  // version
	img = append(img, 1)                  // n_fields
	img = append(img, 0, 1)               // n_rows = 1 (big-endian)
	img = append(img, 0, 0)               // n_symbols = 0
	img = append(img, 1)                  // n_outcomes
	img = append(img, 0)                  // default_outcome
	img = append(img, 0, 0)               // reserved

	// one field entry: name_len, name, width::16, kind, valid_index::16, pad
	name := []byte("flag")
	entry := append([]byte{byte(len(name))}, name...)
	entry = append(entry, 0, 1, 0x01, 0, 0) // width=1, kind=1 (boolean), valid_index=0
	for len(entry) < 16 {
		entry = append(entry, 0)
	}
	img = append(img, entry...)

	// one outcome entry ("routine"), padded to 16 like the field entry
	out := []byte("routine")
	outEntry := append([]byte{byte(len(out))}, out...)
	for len(outEntry) < 16 {
		outEntry = append(outEntry, 0)
	}
	img = append(img, outEntry...)

	// row header: priority::16 = 0, outcome = 0, no comparators
	img = append(img, 0, 0, 0, 0)
	return img
}

func roundTrip(t *testing.T, e *engine, line string) map[string]any {
	t.Helper()
	var req map[string]any
	if err := json.Unmarshal([]byte(line), &req); err != nil {
		t.Fatalf("test wrote a bad request line: %v", err)
	}
	id := uint64(0)
	if v, ok := req["id"].(float64); ok {
		id = uint64(v)
	}
	resp := e.handle(requestFromMap(t, req, id))
	buf, err := json.Marshal(resp)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(buf, &m); err != nil {
		t.Fatalf("response is not JSON: %v", err)
	}
	return m
}

func requestFromMap(t *testing.T, req map[string]any, id uint64) request {
	t.Helper()
	r := request{ID: id}
	if v, ok := req["cmd"].(string); ok {
		r.Cmd = v
	}
	switch b := req["bank"].(type) {
	case float64:
		bank := uint32(b)
		r.Bank = &bank
	case string:
		t.Fatalf("bank must be a number, got %q", b)
	}
	if v, ok := req["image"].(string); ok {
		r.Image = v
	}
	if arr, ok := req["packet"].([]any); ok {
		for _, w := range arr {
			f, ok := w.(float64)
			if !ok {
				t.Fatalf("packet words must be numbers")
			}
			r.Packet = append(r.Packet, uint32(f))
		}
	}
	return r
}

func wantRefused(t *testing.T, resp map[string]any, code string) {
	t.Helper()
	if resp["ok"] != false {
		t.Fatalf("expected ok:false, got %v (%v)", resp["ok"], resp)
	}
	if resp["error"] != code {
		t.Fatalf("expected error %q, got %q (%v)", code, resp["error"], resp)
	}
}

func wantCarried(t *testing.T, resp map[string]any) {
	t.Helper()
	for _, key := range []string{"id", "ok", "generation", "epoch", "tick"} {
		if _, present := resp[key]; !present {
			t.Fatalf("response missing %q: %v", key, resp)
		}
	}
}

func TestProtocolRefusalsAndEcho(t *testing.T) {
	e := newNullEngine()

	resp := roundTrip(t, e, `{"id":1,"cmd":"hello"}`)
	wantCarried(t, resp)
	if resp["ok"] != true {
		t.Fatalf("hello: %v", resp)
	}
	gen, _ := resp["generation"].(string)
	if !strings.Contains(gen, "-n0") {
		t.Fatalf("generation %q does not carry the boot id and nonce", gen)
	}

	// every response echoes the request id
	resp = roundTrip(t, e, `{"id":42,"cmd":"status"}`)
	if resp["id"] != float64(42) {
		t.Fatalf("id not echoed: %v", resp["id"])
	}
	inflight, ok := resp["in_flight"].([]any)
	if !ok || len(inflight) != 2 {
		t.Fatalf("status must carry the two in-flight counters: %v", resp)
	}

	// a bank register the contract never names is refused everywhere, as is
	// a missing one
	for _, line := range []string{
		`{"id":1,"cmd":"load","bank":2,"image":"AAAA"}`,
		`{"id":2,"cmd":"eval","bank":7,"packet":[1]}`,
		`{"id":3,"cmd":"activate"}`,
		`{"id":4,"cmd":"release"}`,
	} {
		wantRefused(t, roundTrip(t, e, line), "bad_bank")
	}

	// packet-word bounds: one validity word plus at most fifteen value words
	wantRefused(t, roundTrip(t, e, `{"id":1,"cmd":"eval","bank":0,"packet":[]}`), "bad_packet")
	long := make([]any, 17)
	for i := range long {
		long[i] = 0
	}
	buf, _ := json.Marshal(map[string]any{"id": 2, "cmd": "eval", "bank": 0, "packet": long})
	wantRefused(t, roundTrip(t, e, string(buf)), "bad_packet")

	// the null backend holds no image, so activate is the bank_not_loaded
	// refusal — the same code the fabric answers on the bus
	wantRefused(t, roundTrip(t, e, `{"id":3,"cmd":"activate","bank":0}`), "bank_not_loaded")

	// release is the soft purge: refused while the bank's in-flight register
	// is non-zero, never brutal
	e.regs.write(regInFlight+1, 1)
	wantRefused(t, roundTrip(t, e, `{"id":4,"cmd":"release","bank":1}`), "in_flight")
	resp = roundTrip(t, e, `{"id":5,"cmd":"release","bank":0}`)
	if resp["ok"] != true {
		t.Fatalf("release at zero in flight: %v", resp)
	}

	// a load whose bytes are not a wire-v1 image is refused before any word
	// reaches the stream window
	wantRefused(t, roundTrip(t, e, `{"id":6,"cmd":"load","bank":0,"image":"AAAA"}`), "bad_image")
	resp = roundTrip(t, e, fmt.Sprintf(`{"id":7,"cmd":"load","bank":0,"image":%q}`,
		base64.StdEncoding.EncodeToString(minimalImage())))
	if resp["ok"] != true {
		t.Fatalf("load of a legal image: %v", resp)
	}

	// evaluate on the null backend: the result word is whatever the register
	// holds — (value::30 <<< 2) + status::2, exactly the fabric's packing
	e.regs.write(regResult, (5<<2)|2)
	resp = roundTrip(t, e, `{"id":8,"cmd":"eval","bank":0,"packet":[1,1]}`)
	if resp["status"] != float64(2) || resp["value"] != float64(5) {
		t.Fatalf("eval must decode RESULT's packing: %v", resp)
	}
}

func TestImageBytesGolden(t *testing.T) {
	golden := filepath.Join("..", "test", "support", "fpga", "wire_golden.jsonl")
	data, err := os.ReadFile(golden)
	if err != nil {
		t.Skipf("golden file not available outside the repository checkout: %v", err)
	}
	n := 0
	for _, line := range strings.Split(string(data), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var v struct {
			ImageB64 string `json:"image_b64"`
			Name     string `json:"name"`
		}
		if err := json.Unmarshal([]byte(line), &v); err != nil {
			t.Fatalf("golden line %d: %v", n, err)
		}
		img, err := base64.StdEncoding.DecodeString(v.ImageB64)
		if err != nil {
			t.Fatalf("%s: %v", v.Name, err)
		}
		total, err := imageBytes(img)
		if err != nil {
			t.Fatalf("%s: imageBytes refused a real encoder output: %v", v.Name, err)
		}
		if total != len(img) {
			t.Fatalf("%s: declared length %d != actual %d", v.Name, total, len(img))
		}
		n++
	}
	if n == 0 {
		t.Fatal("no golden vectors found")
	}
}

func TestGenerationTracksFabricReset(t *testing.T) {
	e := newNullEngine()

	e.regs.write(regEpoch, 5)
	e.observe(e.regs.read(regEpoch))
	before := e.generation()

	// a fabric reload rewinds the epoch: the nonce folds the change into
	// every generation from then on, even though the daemon survived
	e.regs.write(regEpoch, 1)
	e.observe(e.regs.read(regEpoch))
	after := e.generation()
	if before == after {
		t.Fatalf("generation %q did not change across the reset", before)
	}
	if !strings.Contains(after, "-n1") {
		t.Fatalf("generation %q does not carry the reset nonce", after)
	}

	e.regs.write(regEpoch, 2)
	e.observe(e.regs.read(regEpoch))
	if e.generation() != after {
		t.Fatal("a growing epoch must not bump the nonce")
	}
}

// The TCP framing itself: two pipelined requests in one write come back as
// two newline-delimited responses.
func TestServeLineFraming(t *testing.T) {
	e := newNullEngine()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	go serve(ln, e)

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()

	_, err = fmt.Fprintf(conn, "{\"id\":1,\"cmd\":\"hello\"}\n{\"id\":2,\"cmd\":\"status\"}\n")
	if err != nil {
		t.Fatalf("write: %v", err)
	}
	sc := bufio.NewScanner(conn)
	if !sc.Scan() {
		t.Fatalf("no first response: %v", sc.Err())
	}
	var first map[string]any
	if err := json.Unmarshal(sc.Bytes(), &first); err != nil {
		t.Fatalf("first response: %v (%q)", err, sc.Bytes())
	}
	if first["id"] != float64(1) {
		t.Fatalf("first response id: %v", first["id"])
	}
	if !sc.Scan() {
		t.Fatalf("no second response: %v", sc.Err())
	}
	var second map[string]any
	if err := json.Unmarshal(sc.Bytes(), &second); err != nil {
		t.Fatalf("second response: %v (%q)", err, sc.Bytes())
	}
	if second["id"] != float64(2) {
		t.Fatalf("second response id: %v", second["id"])
	}
}
