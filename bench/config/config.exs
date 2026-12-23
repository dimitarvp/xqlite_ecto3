import Config

# Both NIFs are built from source by the same C compiler: xqlite through
# XQLITE_BUILD=true, exqlite through this line instead of a downloaded binary.
config :exqlite, force_build: true
