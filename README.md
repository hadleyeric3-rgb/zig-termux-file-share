# Zig 0.17.1 Termux LAN File Share

Standard-library-only, read-only HTTP file sharing.
No libc, no C linking, no third-party packages.

Build:
zig build -Doptimize=ReleaseFast

Run:
./zig-out/bin/file-share

Browse:
http://PHONE_LAN_IP:8080/

Root:
$HOME/storage

The default ROOT in src/main.zig is the standard Termux path.
Check it against your actual $HOME/storage.

This server is read-only and has no authentication or TLS.
Use only on a trusted LAN. Stop with Ctrl-C.
