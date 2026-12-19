# awg-manager

Manage an AmneziaWG server and IPv4 client profiles from Bash. New servers use
**AWG 3.0**. Existing manager-generated AWG 2.0 profiles stay unchanged until
you explicitly migrate them.

## Install on Debian or Ubuntu

Use an AMD64 system with systemd, TUN support, and root access. From a checked-out
copy of this repository, run the following commands. Replace the example hostname
with your public server address.

```bash
sudo bash init.sh install
sudo /etc/amnezia/amneziawg/awg-manager.sh -i -s vpn.example.com
sudo awg show awg0 listen-port
```

Allow the reported UDP port through the host and provider firewalls. The manager
uses `10.10.10.0/24`, IPv4 forwarding and iptables masquerading. Use `-I eth0`
during initialization to override automatic outbound interface selection.
Add `-v 2.0` at initialization if clients still require legacy profiles.

The installer builds [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go/tree/v3.0.20260805)
and [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools/releases/tag/v3.0.20260805)
at `v3.0.20260805`. It checks SHA-256 digests for both archives and its temporary
Go toolchain. It installs the adjacent manager script when available and otherwise
downloads it from this repository's master branch. Prefer a local checkout for
reproducible installs.

The upstream `awg-quick` tries a kernel module first. If one is installed, check
that it supports AWG 3.0. Installing the Go daemon does not upgrade a kernel module.

## Manage users

```bash
manager=/etc/amnezia/amneziawg/awg-manager.sh
umask 077
sudo "$manager" -c -u alice -p > alice.conf
sudo "$manager" -u alice -q
sudo "$manager" -u alice -L
sudo "$manager" -u alice -U
sudo "$manager" -u alice -d
```

Import the file or QR code into an AWG 3.0-capable client. Both contain private
keys. Use `-p` alone with `-u USER` to export again. Locking with `-L` keeps the
client files, unlocking with `-U` restores access, and deleting with `-d` removes
the files. Usernames must begin with a letter, digit or underscore and can also
contain dots, hyphens, plus signs and @. The name `awg0` is reserved.

The manager shares one separately generated `HeaderProtectionKey` across the
server and clients. All four padding values must be at least 12 when this key
is present. Optional interface fields such as `ContentPaddingAddition`,
`RekeyAfterTime`, `RekeyTimeout`, `RejectAfterTime`, `KeepaliveTimeout`,
`MaxHandshakeAttempts` and `I1` through `I5` are copied to newly created clients.
Existing exports are stored files. Editing the server does not refresh them.

## Upgrade an existing server

Schedule a maintenance window and retain access outside the VPN. Back up
`/etc/amnezia/amneziawg` securely before upgrading. An update restarts a running
`awg0` and preserves its profile. Run from the new checkout.

```bash
sudo bash init.sh update
sudo bash init.sh status
manager=/etc/amnezia/amneziawg/awg-manager.sh
sudo "$manager" --status
sudo "$manager" --migrate 3.0 --dry-run
```

The dry run stages and checks local profiles without switching the interface.
It cannot check remote client support. The migration targets configurations
created by this manager with S1 through S4. It preserves keys, peer membership,
addresses and endpoints, adds header protection, and raises low padding values
to 12. It includes locked clients and leaves them locked.

**All clients must reimport their profiles after migration.** Run the following
when ready to switch, then export each client's updated file privately.

```bash
sudo "$manager" --migrate 3.0
sudo "$manager" --status
umask 077
sudo "$manager" -u alice -p > alice.conf
sudo awg show awg0 latest-handshakes
```

Verify traffic in both directions from a connected client. Status checks the
live header protection setting. It cannot confirm end-to-end connectivity.
For startup failures inspect `journalctl -u awg-quick@awg0`.

### Recovery

A failed migration attempts to restore the previous profiles automatically.
To undo a successful migration before making further changes, run
`sudo "$manager" --rollback`. Clients then need their previous profiles.
The manager refuses to overwrite subsequent configuration changes. Review
`/etc/amnezia/amneziawg/.pre-awg3` manually in that case.

To restore the previous installation after reverting the profile, run
`sudo bash init.sh rollback` from the checkout. The installer stores one
previous file set in `/var/backups/awg-manager`. It does not roll back apt packages.

## SHM

Use `shm_actions_script.sh` as an SHM template. The CREATE event stores the plain
client configuration under both existing storage names. Trigger REFRESH for each
user after migration or rollback to replace stored copies without unlocking users.
The manager never contacts SHM directly.

## Tests

Run `bash tests/manager.sh` with Bash 5, AWG 3.0 tools, qrencode and sha256sum.
Set `AWG_BIN` to the absolute path of a locally built tools binary if needed.
The tests use temporary files, real key generation and configuration parsing,
and simulated system services.

For a two-peer traffic check, set `AWG_GO_SRC` to the absolute path of the
extracted Go source at the pinned tag. The test copies it to a temporary directory
and runs the generated profile through upstream's in-memory devices three times.
The test completes a pending virtual TUN read before measuring traffic because
the upstream reader can start before S4 is applied. The first packet may be
dropped at startup. Verify startup, routing and client interoperability on Linux
before deploying.
