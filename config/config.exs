import Config

# Ash 3.43+: how string max_length counts. Codepoints matches how SQL data
# layers count, so validation is consistent between the host and the database.
config :ash, default_string_length_count: :codepoints

import_config "test.exs"
