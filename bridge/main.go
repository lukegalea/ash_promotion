// Command mister_bridge is the ARM-side daemon of programme wave W6b (the
// board-free half): it mmaps the table engine's registers through the
// Cyclone V HPS-to-FPGA *lightweight* bridge and serves the package's
// `AshPromotion.Device.Bridge` backend over line-delimited JSON on TCP :4317.
//
// Register map: transcribed from rtl/table_engine.sv (the W6a core — its
// header is the contract; addresses are never invented here). The HPS sees
// the map at 0xFF200000 + 4*reg; rtl/mister/README.md is the human table.
//
// Protocol (one JSON object per line, both directions):
//
//	-> {"id":1,"cmd":"hello"}
//	<- {"id":1,"ok":true,"generation":"…","epoch":0,"tick":12}
//	-> {"id":2,"cmd":"load","bank":0,"image":"<base64 wire-v1 bytes>"}
//	-> {"id":3,"cmd":"eval","bank":0,"packet":[w0,w1,…]}      <- adds "status","value"
//	-> {"id":4,"cmd":"activate","bank":1}                     <- adds fresh "epoch"
//	-> {"id":5,"cmd":"status"}                                <- adds "dropped","in_flight":[n0,n1]
//	-> {"id":6,"cmd":"release","bank":1}
//
// Every response carries id, ok, generation, epoch, tick; refusals are
// {"ok":false,"error":"<code>"} with the code strings "bad_bank",
// "bad_packet", "bad_image", "busy", "bank_not_loaded", "in_flight" — the
// Elixir backend maps them to the Device behaviour's refusal atoms.
//
// The generation string composes the fabric's GENERATION register with this
// daemon's boot id and a reset nonce: it changes when the daemon restarts AND
// when the fabric changes (a core load re-arms the register and rewinds the
// epoch, which the daemon observes on its next command) — the drift signal
// the slot contract carries.
//
// The rules of engagement, in code: this daemon NEVER opens /dev/MiSTer_cmd
// (and never opens anything O_WRONLY on it) — loading a core switches the
// CRT's mode and is the owner's attended act, performed by hand with
// `echo "load_core …" > /dev/MiSTer_cmd`. This program only mmaps
// /dev/mem read-write at the bridge window and serves TCP on the LAN port.
//
// Build (the proven static ARMv7 recipe) — `make -C bridge build`:
//
//	CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 go build -trimpath -o mister_bridge .
//
// Deploy is owner-side (scp into /media/fat/Scripts/shift-left/, md5sum on
// both sides, run under tmux) — see bridge/README.md.
package main

import (
	"bufio"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// --- register map (transcribed from rtl/table_engine.sv) --------------------

const (
	regPacketBase  = 0x00 // 0x00..0x0F packet words (write; word 0 = validity bits)
	regCMD         = 0x10 // write bit0=evaluate; read bit0=engine busy
	regResult      = 0x11 // (value::30 <<< 2) + status::2
	regTick        = 0x12
	regEpoch       = 0x13
	regInFlight    = 0x14 // bank 0; 0x15 = bank 1
	regDropped     = 0x16
	regGeneration  = 0x17
	regBankSelect  = 0x18
	regActivate    = 0x19
	regRelease     = 0x1A
	regImageStream = 0x20 // 0x20..0x2F, aliased: one 32-bit word per write
	regTraceBase   = 0x30 // 0x30..0xAF, 64 entries × (result word, tick)

	// HPS-side window of the lightweight bridge (Cyclone V): the CPU maps the
	// registers at hpsBase + 4*reg.
	hpsBase    = 0xFF200000
	mapPage    = 4096    // armv7 kernel page size; 0xFF200000 is a multiple
	mapBytes   = mapPage // the map is one whole page: register 0xAF lives at byte 0x2FC
	cmdEvalBit = 1 << 0  // CMD bit 0: evaluate / busy
	pollTick   = 100 * time.Microsecond
	pollLimit  = 2 * time.Second // a full-cap scan is well under 1 ms at 50 MHz
)

// --- register file ------------------------------------------------------------

// regfile is the 32-bit word window the engine answers on. Offsets are the
// engine's WORD addresses (the register map above); the /dev/mem map places
// word R at byte 4R, which is exactly words[R] of the uint32 view. Two
// backends: the real /dev/mem map, and a plain slice (flag -null) so the
// protocol layer is provable on a machine without the bridge. The null
// backend holds no engine semantics — the register semantics are the
// fabric's, proven by the cocotb testbenches (rtl/Makefile) and on the
// board by the attended board check; the null backend exists so CI can
// exercise bytes, ids and refusal mapping, never to fake a device.
type regfile interface {
	read(off uint32) uint32
	write(off uint32, val uint32)
}

type memRegs struct {
	words []uint32
	// null: the flag -null register file (protocol smoke). It clears the CMD
	// busy bit on read — the one register behavior a completion-less file
	// needs for the eval choreography (write packet, CMD, poll busy, read
	// RESULT) to terminate. The real /dev/mem map is untouched: the fabric
	// itself clears the bit when the scan completes.
	null bool
}

func (m *memRegs) read(off uint32) uint32 {
	if m.null && off == regCMD {
		return m.words[off] &^ cmdEvalBit
	}
	return m.words[off]
}

func (m *memRegs) write(off uint32, v uint32) { m.words[off] = v }

// mmapRegs maps [base, base+mapBytes) of path as 32-bit little-endian words.
//
// armv7 page handling: the kernel uses 4 KiB pages, and mmap(2) requires a
// page-aligned file offset — anything else fails with EINVAL. The lightweight
// window base 0xFF200000 is 4 KiB-aligned, so offset == base maps the
// engine's word 0 exactly at the start of the mapping, and the map is one
// whole page — 1024 words, comfortably past the trace's last register
// (0xAF, byte 0x2FC). MAP_SHARED is required for stores to reach the
// fabric; armv7 Linux is little-endian, so the CPU's 32-bit stores put the
// same word value on the AXI bus the Elixir encoder produced.
func mmapRegs(path string, base int64) (*memRegs, func() error, error) {
	if base%int64(mapPage) != 0 {
		return nil, nil, fmt.Errorf("base %#x is not %d-byte aligned", base, mapPage)
	}

	f, err := os.OpenFile(path, os.O_RDWR|os.O_SYNC, 0)
	if err != nil {
		return nil, nil, fmt.Errorf("open %s: %w", path, err)
	}
	defer f.Close()

	buf, err := syscall.Mmap(int(f.Fd()), base, mapBytes,
		syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		return nil, nil, fmt.Errorf("mmap %s at %#x: %w", path, base, err)
	}

	words := unsafe.Slice((*uint32)(unsafe.Pointer(&buf[0])), mapBytes/4)
	return &memRegs{words: words}, func() error { return syscall.Munmap(buf) }, nil
}

// --- the engine front end -------------------------------------------------------

type engine struct {
	mu   sync.Mutex
	regs regfile
	boot string // random per process start
	// fabric-reset watch: every command observes the epoch; a rewind means
	// the fabric changed under us (a core load), and the nonce folds that
	// into every generation string from then on.
	lastEpoch uint32
	nonce     uint32
}

func newEngine(regs regfile) *engine {
	boot := make([]byte, 4)
	if _, err := rand.Read(boot); err != nil {
		boot = []byte{0xDE, 0xAD, 0xBE, 0xEF} // unreachable in practice; never a crash over entropy
	}
	return &engine{regs: regs, boot: fmt.Sprintf("%x", boot)}
}

func (e *engine) generation() string {
	return fmt.Sprintf("%08x-%s-n%d", e.regs.read(regGeneration), e.boot, e.nonce)
}

// observe folds a fabric reset into the generation. The epoch only ever
// grows between ACTIVATEs; a smaller value than the last one seen means the
// fabric was reloaded.
func (e *engine) observe(epoch uint32) {
	if epoch < e.lastEpoch {
		e.nonce++
	}
	e.lastEpoch = epoch
}

func (e *engine) waitIdle() error {
	deadline := time.Now().Add(pollLimit)
	for {
		if e.regs.read(regCMD)&cmdEvalBit == 0 {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("engine busy for %s", pollLimit)
		}
		time.Sleep(pollTick)
	}
}

func (e *engine) inFlight(bank uint32) uint32 {
	return e.regs.read(regInFlight + bank)
}

// loadBaseImage streams one wire-v1 image into `bank`, mirroring exactly what
// AshPromotion.Fpga.Wire.encode_image produced: header 14 bytes ("APTI",
// version, n_fields, n_rows, n_symbols, n_outcomes, default, reserved),
// 16-byte field entries, 16-byte symbol/outcome entries, then rows of
// 4 + 12*comparators bytes — all big-endian inside the binary, packed into
// 32-bit words little-endian (byte 4k in the LSB) for the stream window.
//
// The fabric exposes no load-complete register: the parser consumes one byte
// per clock and commits atomically (a malformed stream leaves the bank
// untouched). The daemon refuses a malformed header itself, writes exactly
// the declared byte count as words, then waits a fixed drain window
// (1 ms ≫ 16 bytes at 1 byte/clk = 320 ns) before answering. The committed
// image is verified by evaluation — that is what the attended board check
// does; `ok` here means "the stream was delivered".
func (e *engine) loadBaseImage(bank uint32, img []byte) (string, error) {
	total, err := imageBytes(img)
	if err != nil {
		return "", err
	}
	if len(img) != total {
		// bytes beyond the declared structure are a decode refusal upstream
		// (Wire.decode_image's check_trailing): streaming them would hand the
		// parser the leading words of a second load
		return "", fmt.Errorf("bad_image")
	}
	if err := e.waitIdle(); err != nil {
		return "", err
	}
	if e.inFlight(bank) != 0 {
		return "", fmt.Errorf("in_flight") // the fabric would refuse the stream's first word
	}
	e.regs.write(regBankSelect, bank)
	for off := 0; off < len(img); off += 4 {
		var word uint32
		end := off + 4
		if end > len(img) {
			end = len(img)
		}
		for i, b := range img[off:end] {
			word |= uint32(b) << (8 * uint(i))
		}
		e.regs.write(regImageStream, word)
		// pacing: the parser consumes one byte per clock (four clocks per
		// word) and its 16-byte buffer silently drops a word that arrives
		// while full (bcount > 12); a stream starved of words for 128 clocks
		// aborts. On the board /dev/mem stores can retire faster than one
		// word per four clocks (2027-01-01: occasional corrupted loads), so
		// hold a ~300 ns gap between words: well over four clocks (80 ns)
		// and well under the 2.56 us abort window.
		spinUntil(time.Now().Add(300 * time.Nanosecond))
	}
	time.Sleep(time.Millisecond) // the drain window; see the doc comment
	return "ok", nil
}

// imageBytes validates the wire-v1 header and returns the image's declared
// total byte count (the stream must carry exactly this many bytes; the
// fabric refuses trailing structure). Transcribed from
// AshPromotion.Fpga.Wire (header 14 B, entries 16 B, comparator 12 B).
func imageBytes(img []byte) (int, error) {
	if len(img) < 14 {
		return 0, fmt.Errorf("bad_image")
	}
	if string(img[0:4]) != "APTI" || img[4] != 1 {
		return 0, fmt.Errorf("bad_image")
	}
	nFields := int(img[5])
	nRows := int(binary.BigEndian.Uint16(img[6:8]))
	nSymbols := int(binary.BigEndian.Uint16(img[8:10]))
	nOutcomes := int(img[10])
	if nFields < 1 || nFields > 32 || nRows > 256 {
		return 0, fmt.Errorf("bad_image")
	}

	off := 14 + 16*(nFields+nSymbols+nOutcomes)
	for i := 0; i < nRows; i++ {
		if off+4 > len(img) {
			return 0, fmt.Errorf("bad_image")
		}
		comps := int(img[off+3])
		if comps > 8 {
			return 0, fmt.Errorf("bad_image")
		}
		off += 4 + 12*comps
	}
	if off > len(img) {
		return 0, fmt.Errorf("bad_image")
	}
	return off, nil
}

// evaluate drives one packet: BANK_SELECT, the packet words into 0x00..,
// CMD bit 0, then polls the busy bit and reads the completion. A refused
// evaluate is a completion (status 2; the fabric counted it in DROPPED),
// never a protocol error.
func (e *engine) evaluate(bank uint32, packet []uint32) (status, value, tick uint32, err error) {
	if len(packet) < 1 || len(packet) > 16 {
		return 0, 0, 0, fmt.Errorf("bad_packet")
	}
	if err := e.waitIdle(); err != nil {
		return 0, 0, 0, err
	}
	e.regs.write(regBankSelect, bank)
	for i, w := range packet {
		e.regs.write(uint32(i), w)
	}
	e.regs.write(regCMD, cmdEvalBit)
	if err := e.waitIdle(); err != nil {
		return 0, 0, 0, err
	}
	word := e.regs.read(regResult)
	return word & 3, word >> 2, e.regs.read(regTick), nil
}

// activate switches the device over to `bank`: BANK_SELECT then ACTIVATE.
// The fabric bumps EPOCH and GENERATION only when the bank holds an image;
// an unchanged epoch is the bank_not_loaded refusal, observed on the bus.
func (e *engine) activate(bank uint32) (epoch uint32, gen string, err error) {
	before := e.regs.read(regEpoch)
	e.regs.write(regBankSelect, bank)
	e.regs.write(regActivate, bank)
	after := e.regs.read(regEpoch)
	if after == before {
		return 0, "", fmt.Errorf("bank_not_loaded")
	}
	return after, e.generation(), nil
}

// release soft-purges `bank`: refused while the bank's in-flight count is
// non-zero (never brutal). A release that raced a stream load cannot happen
// from this daemon: every command holds e.mu and a load completes inside
// its command, so the fabric's load FSM is idle between commands.
func (e *engine) release(bank uint32) error {
	if e.inFlight(bank) != 0 {
		return fmt.Errorf("in_flight")
	}
	e.regs.write(regRelease, bank)
	return nil
}

func spinUntil(t time.Time) {
	for time.Now().Before(t) {
	}
}

// --- the protocol ------------------------------------------------------------------

type request struct {
	ID     uint64   `json:"id"`
	Cmd    string   `json:"cmd"`
	Bank   *uint32  `json:"bank"`
	Image  string   `json:"image"`
	Packet []uint32 `json:"packet"`
	Reg    *uint32  `json:"reg"`
}

type response struct {
	ID         uint64   `json:"id"`
	OK         bool     `json:"ok"`
	Error      string   `json:"error,omitempty"`
	Generation string   `json:"generation"`
	Epoch      uint32   `json:"epoch"`
	Tick       uint32   `json:"tick"`
	Status     *uint32  `json:"status,omitempty"`
	Value      *uint32  `json:"value,omitempty"`
	Dropped    *uint32  `json:"dropped,omitempty"`
	InFlight   []uint32 `json:"in_flight,omitempty"`
}

// snapshot builds the response shell every reply carries.
func (e *engine) snapshot(id uint64) response {
	epoch := e.regs.read(regEpoch)
	tick := e.regs.read(regTick)
	e.observe(epoch)
	return response{
		ID:         id,
		Generation: e.generation(),
		Epoch:      epoch,
		Tick:       tick,
	}
}

func (e *engine) handle(req request) response {
	// one command at a time: the fabric is a single engine, a load completes
	// inside its command, and every read below sees a quiescent register file.
	e.mu.Lock()
	defer e.mu.Unlock()

	resp := e.snapshot(req.ID)
	bad := func(code string) response {
		resp.OK = false
		resp.Error = code
		return resp
	}

	bank := func() (uint32, bool) {
		if req.Bank == nil || *req.Bank > 1 {
			return 0, false
		}
		return *req.Bank, true
	}

	switch req.Cmd {
	case "hello":
		resp.OK = true
		return resp

	case "peek":
		if req.Reg == nil || *req.Reg > 0xFF {
			return bad("bad_reg")
		}
		v := e.regs.read(*req.Reg)
		resp.Value = &v
		resp.OK = true
		return resp

	case "status":
		resp.OK = true
		resp.Dropped = u32p(e.regs.read(regDropped))
		resp.InFlight = []uint32{e.inFlight(0), e.inFlight(1)}
		return resp

	case "load":
		b, ok := bank()
		if !ok {
			return bad("bad_bank")
		}
		img, err := base64.StdEncoding.DecodeString(req.Image)
		if err != nil {
			return bad("bad_image")
		}
		if _, err := e.loadBaseImage(b, img); err != nil {
			return bad(err.Error())
		}
		resp.OK = true
		return resp

	case "eval":
		b, ok := bank()
		if !ok {
			return bad("bad_bank")
		}
		status, value, tick, err := e.evaluate(b, req.Packet)
		if err != nil {
			return bad(err.Error())
		}
		e.observe(e.regs.read(regEpoch))
		resp.OK = true
		resp.Status = &status
		resp.Value = &value
		resp.Tick = tick
		return resp

	case "activate":
		b, ok := bank()
		if !ok {
			return bad("bad_bank")
		}
		epoch, gen, err := e.activate(b)
		if err != nil {
			return bad(err.Error())
		}
		resp.OK = true
		resp.Epoch = epoch
		resp.Generation = gen
		return resp

	case "release":
		b, ok := bank()
		if !ok {
			return bad("bad_bank")
		}
		if err := e.release(b); err != nil {
			return bad(err.Error())
		}
		resp.OK = true
		return resp

	default:
		return bad("bad_request")
	}
}

func u32p(v uint32) *uint32 { return &v }

func serve(ln net.Listener, e *engine) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			defer c.Close()
			log.Printf("client %s", c.RemoteAddr())
			sc := bufio.NewScanner(c)
			sc.Buffer(make([]byte, 64*1024), 4*1024*1024) // an image at the cap is ~35 KB base64
			w := bufio.NewWriter(c)
			for sc.Scan() {
				line := sc.Bytes()
				if len(line) == 0 {
					continue
				}
				var req request
				if err := json.Unmarshal(line, &req); err != nil {
					resp := e.snapshot(0)
					resp.OK = false
					resp.Error = "bad_request"
					writeResponse(w, resp)
					continue
				}
				writeResponse(w, e.handle(req))
			}
			log.Printf("client %s gone", c.RemoteAddr())
		}(conn)
	}
}

func writeResponse(w *bufio.Writer, resp response) {
	buf, err := json.Marshal(resp)
	if err != nil {
		log.Printf("marshal: %v", err)
		return
	}
	w.Write(buf)
	w.WriteByte('\n')
	w.Flush()
}

func main() {
	addr := flag.String("addr", ":4317", "TCP listen address")
	memPath := flag.String("mem", "/dev/mem", "raw memory device")
	base := flag.Int64("base", hpsBase, "register window base (must be page-aligned)")
	nullRegs := flag.Bool("null", false, "back the registers with RAM (protocol smoke on a machine without the bridge; never for a real device)")
	flag.Parse()
	log.SetFlags(log.Ltime | log.Lmicroseconds)
	log.Printf("mister_bridge: addr=%s base=%#x null=%v", *addr, *base, *nullRegs)

	var e *engine
	if *nullRegs {
		e = newEngine(&memRegs{words: make([]uint32, mapBytes/4), null: true})
	} else {
		regs, unmap, err := mmapRegs(*memPath, *base)
		if err != nil {
			log.Fatalf("registers: %v", err)
		}
		defer unmap()
		e = newEngine(regs)
	}

	ln, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatalf("listen: %v", err)
	}

	done := make(chan os.Signal, 1)
	signal.Notify(done, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-done
		log.Printf("shutting down")
		ln.Close()
	}()
	serve(ln, e)
}
