# SSH host certificate authority (offline P-384 CA)

This runbook introduces an OpenSSH **host** certificate authority so that a host-key
rotation is invisible to clients: one `@cert-authority` line replaces per-client,
per-account `known_hosts` edits. It also makes a later move to post-quantum signatures
a re-sign plus one new trust line, not a per-host redistribution. Tracked as BROKKR-183.

Honest scope: this adds no post-quantum security. Host authentication is not a
harvest-now-decrypt-later target, and key exchange is a separate setting. This is
baseline alignment plus operational agility.

Nothing here runs unattended. Every host change is its own owner-attended step with
target, command, verification and rollback agreed first, an audit event and a reversal
recipe. Creating this document touches no machine.

## Public-repository rules

Everything below uses reserved example values: `*.lan.example`, `host1`,
`SHA256:<fingerprint>`. Keep the real names, fingerprints, CA public key, revocation
list (KRL) and the issuance ledger in the private ops repository, never here.

Where each command runs is marked **[workstation]** (the operator's own computer, or the
offline medium mounted on it), **[host]** (the SSH server being enrolled, as the
operator, with `sudo` where shown) or **[client]** (any machine that connects to hosts).
Run commands one at a time. In zsh, keep `!` out of double quotes; the commands below
use single quotes.

M5 is out of scope for direct changes from this repository. M5 host changes belong to the
`gille-inference` project: file an `INFER` ticket there and follow its runbooks.

## Prerequisites and verified behaviour

Depends on the SSH key inventory and verification phase of BROKKR-182 and, per host, on
the Tailscale-to-OpenSSH cutover ([control-node-openssh-cutover.md](control-node-openssh-cutover.md)).

These behaviours were checked on a throwaway CA, host key and loopback `sshd` with OpenSSH
9.6p1 (no real host, key or network involved). The hosts in this estate run newer OpenSSH
releases (10.x), so repeat the checks with the installed versions of every client and host
before the first production signing, and record the result in the private ledger.

| Item | Result on OpenSSH 9.6p1 |
|---|---|
| A certificate with no principals is valid for any host name | **Confirmed.** Never issue one; always pass `-n`. |
| A wrong principal is refused | Confirmed (`name is not a listed principal`, then the client retries the plain key). |
| A client skips an unknown-type `@cert-authority` line | Confirmed: `parse error in hostkeys file`, logged at debug level, the valid line still works. Recheck with a genuinely new key type before a PQ CA rotation. |
| `CASignatureAlgorithms` and `HostKeyAlgorithms` accept `ecdsa-sha2-nistp384` | Confirmed. `CASignatureAlgorithms` takes the plain name; a list without it refuses the certificate. |
| Missing or unreadable `RevokedHostKeys` file | **Fails closed**: the client refuses the host. A file that is not a KRL (`invalid format`) also refuses it. An empty KRL (`ssh-keygen -k -f krl -s ca.pub -z 1 /dev/null`) is accepted. |
| Revoking a certificate by serial | Confirmed: `ssh-keygen -k -u ... -z 2 spec` with `serial: 1006` in the spec file blocks it, and `ssh-keygen -Q -f krl cert.pub` reports `REVOKED`. `-z` in `-k` mode is the KRL version, not a certificate serial. |
| Expired or not-yet-valid certificate | Refused (`expired`, `not yet valid`). With a plain `known_hosts` line still present the client falls back to the raw key and **silently succeeds**, which masks the expiry; with cert-only pinning it fails closed. |
| `UpdateHostKeys` after a certificate login | With only a CA line in the user's file, `known_hosts` was left unchanged (no plain line added). |
| `ssh-keygen -R <name>` | Edits only the file given or the invoking user's `known_hosts`. |
| An explicit `HostKey` replaces the default key set | Documented in `sshd_config(5)`; the example drop-in therefore also names the Ed25519 key. |

Still to be checked on the real machines (cannot be done from this repository's tests):

- [ ] The macOS client: `ssh_config.d` and the global `ssh_known_hosts` survive OS updates.
- [ ] Every client implementation that connects (paramiko, libssh2, Go, `rsync`, deploy
      scripts) accepts a certificate-only host: only OpenSSH was tested.
- [ ] If a hardware token is used: P-384 signing over PKCS#11 with a test signature.

Tailscale SSH hosts: `tailscaled` is the SSH server on tailnet port 22 and never reads
`HostCertificate`, so certificates have no effect there. Do not put a tailnet name under
the cert-pinned `Host` block until that host serves OpenSSH on the route in question.
A host that answers OpenSSH on a LAN fallback alias can be enrolled for that route now.

## 1. Create the CA (once)

Key type: **ECDSA P-384**. Ed25519 would defeat the purpose (it is what current guidance
flags), and RSA-3072/4096 is an acceptable but bulkier second choice. The CA key type
fixes the certificate signature algorithm; the host key being certified is separate.

Generate directly on an encrypted medium, never on the workstation's regular disk:

**[workstation]**, with the encrypted disk image or encrypted USB stick mounted at
`/Volumes/ca-medium` (example path):

```bash
ssh-keygen -t ecdsa -b 384 -a 200 -f /Volumes/ca-medium/host_ca -C 'example-host-ca-2027'
```

- Use a passphrase. Keep the passphrase in the password manager, not stored with the
  media.
- Make two encrypted copies: one in the two separate secure locations. Restore once from the
  second copy to prove it works.
- `host_ca.pub` is public. It is the only file that goes to hosts and clients.
- Use a different key for any later user CA. That is a separate ticket.
- Optional: a PIV token holding P-384 (`ssh-keygen -s ca.pub -D <pkcs11-library>`). Keep the
  file copies anyway. FIDO `sk-ecdsa` keys are P-256 only and not usable for this.

Signing is about once a year plus rotations, and losing the CA is low impact: nothing
breaks until the certificates expire, then add a new CA line and re-sign.

## 2. Give each host one canonical name

Clients match the name used for the `known_hosts` lookup: `HostKeyAlias` if set, else the
resolved `HostName`. Give each host one canonical name under a private suffix, for
example `host1.lan.example`, and set it as `HostKeyAlias` in every `Host` block that
reaches it (LAN alias, tailnet name, short name). Each certificate then carries exactly
one principal.

**[client]** `~/.ssh/config` fragment:

```text
Host host1 host1-lan
    HostKeyAlias host1.lan.example
```

## 3. Enroll a host

Enrollment must not use trust-on-first-use or `ssh-keyscan`. Only public material
travels.

**[host]** Generate a P-384 host key (the Debian default ECDSA key is P-256):

```bash
sudo ssh-keygen -t ecdsa -b 384 -N '' -f /etc/ssh/ssh_host_ecdsa384_key
sudo ssh-keygen -l -f /etc/ssh/ssh_host_ecdsa384_key.pub
```

Compare that fingerprint with what you copy to the workstation. Fetch the public key over
an already-pinned session or from the console, not from the network.

**[workstation]** With the CA medium mounted. `-V` is mandatory: the default validity is
forever. Pick a unique serial `-z` per certificate and keep the ledger:

```bash
ssh-keygen -s /Volumes/ca-medium/host_ca -h \
  -I 'host/host1.lan.example/2027-01-05' \
  -n 'host1.lan.example' \
  -z 1001 \
  -V -1w:+56w \
  ssh_host_ecdsa384_key.pub
ssh-keygen -L -f ssh_host_ecdsa384_key-cert.pub
```

Check in the `-L` output: type `ecdsa-sha2-nistp384-cert-v01@openssh.com host certificate`,
exactly the intended principal, the serial, and a bounded validity. Validity is about 13
months with a backdated start so hosts without a real-time clock do not see "not yet
valid" before time sync. One annual re-signing date keeps this manageable (add a calendar
reminder). Principals are explicit names only: no wildcards, never empty.

Record in the private ledger: date, host, principal, serial, expiry.

**[host]** Copy `ssh_host_ecdsa384_key-cert.pub` back to `/etc/ssh/`, then add an sshd
drop-in (the checked-in example is
[`../network/sshd-host-certificate.example.conf`](../network/sshd-host-certificate.example.conf)):

```text
# /etc/ssh/sshd_config.d/50-brokkr-host-certificate.conf
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_ecdsa384_key
HostCertificate /etc/ssh/ssh_host_ecdsa384_key-cert.pub
```

Name the existing Ed25519 key as well (`HostKey /etc/ssh/ssh_host_ed25519_key`): an explicit
`HostKey` replaces sshd's default key set, so leaving it out stops serving that key and
breaks clients still pinned to it. Keep the Ed25519 `HostKey` until every client has passed the cert-only proof in
section 5. Apply with the house discipline: `sudo sshd -t`, two held sessions open, an
armed rollback (`systemd-run --on-active=5min` that removes the drop-in and reloads), then
`sudo systemctl reload ssh` (never restart), then a fresh-connection proof. Disarm the
rollback only after that proof.

## 4. Roll out the trust anchor to clients

**[client]** One line in `/etc/ssh/ssh_known_hosts` (root-owned) on every machine that
connects, covering service accounts and root:

```text
@cert-authority *.lan.example <contents of host_ca.pub>
```

The public key file already starts with its key type, so paste its whole contents after
the pattern. Put the `HostKeyAlias` setting from section 2 for the same hosts in
`/etc/ssh/ssh_config.d/` as well, so service accounts and root, which have no personal
`~/.ssh/config`, look up the same canonical name. Never use `*` or any pattern that could match github.com or other external hosts.

## 5. Prove it, then tighten

Transition: keep the existing Ed25519 host key and plain `known_hosts` lines until every
client and every automation account has passed the cert-only proof. Automation accounts
are part of the inventory: the Hugin service user (artifact delivery over scp), deploy
scripts, backup jobs and root crons. Each needs the proof from its own account and its own
`known_hosts` or home.

**[client]** Cert-only proof (a file containing only the CA line, nothing else trusted):

```bash
ssh -v \
  -o UserKnownHostsFile=/path/to/ca-only-known-hosts \
  -o GlobalKnownHostsFile=/dev/null \
  -o StrictHostKeyChecking=yes \
  -o HostKeyAlgorithms=ecdsa-sha2-nistp384-cert-v01@openssh.com \
  host1 true
```

Confirm in the `-v` output that the server offered a host certificate and that it was
accepted for the expected CA. Pointing the global file at `/dev/null` is only acceptable in this
proof command, never in scripts.

After every client has passed:

1. Inside the scoped `Host` block only (never `Host *`), pin `HostKeyAlgorithms ecdsa-sha2-nistp384-cert-v01@openssh.com` and
   `CASignatureAlgorithms ecdsa-sha2-nistp384` (the plain name, not the cert variant).
2. Remove plain `known_hosts` lines for enrolled hosts (`ssh-keygen -R <name>`, per account, since it edits only the invoking user's file; the
   global file is edited by hand).
3. Finally drop the Ed25519 `HostKey` from sshd, under the same armed-rollback discipline.

Fail-closed tests: a deliberately expired certificate and a wrong-principal certificate
must both be refused. Also confirm github.com and the Tailscale SSH hosts are unaffected.
Audit scripts for `StrictHostKeyChecking=no`, `accept-new`, and
`UserKnownHostsFile=/dev/null`, the real downgrade path.

`scripts/control-node-ssh-cutover.py` expects an Ed25519 host key fingerprint
(`--expected-host-key-fingerprint`). Update the script and its runbook, with a regression
test, before the Ed25519 key is removed. That follow-up is not part of this document.

## 6. Revocation

Build a key revocation list from day one. It needs only the CA public key.

**[workstation]**

```bash
# empty list first (no spec file entries); -z here is the KRL version, not a cert serial
ssh-keygen -k -f ssh_revoked_hosts -s host_ca.pub -z 1 /dev/null
# later: put one line per revoked certificate in a spec file, then update the list
printf 'serial: 1001\n' > revoke-spec
ssh-keygen -k -u -f ssh_revoked_hosts -s host_ca.pub -z 2 revoke-spec
ssh-keygen -Q -f ssh_revoked_hosts ssh_host_ecdsa384_key-cert.pub
```

The client option is `RevokedHostKeys` (sshd's `RevokedKeys` is for user keys). A KRL is
unsigned, so its integrity comes from how you distribute it. Keep it in the private ops
repository (fingerprints are banned from this public repo) and deploy it to
`/etc/ssh/ssh_revoked_hosts` on each client, referenced from the scoped `Host` block.
**Deploy it empty first**: a missing or unreadable `RevokedHostKeys` file makes the client
refuse all hosts, so install the file, readable by every account, before adding the option.
Test the path and the missing-file failure mode before
relying on it (see the verified-behaviour table).

CA compromise: add an `@revoked` line for the CA key, remove its `@cert-authority` line,
create a new CA and re-sign. The 13-month validity is only a backstop.

## 7. Rotation and recovery

- **Rotate the CA:** several `@cert-authority` lines for the same pattern are all trusted.
  Add the new CA's line, re-sign hosts, then remove the old line. Rehearse this once with a
  throwaway CA before the first real use.
- **Lost CA:** no outage until certificates expire. Restore from the second copy; failing
  that, create a new CA, distribute its line and re-sign.
- **Reinstalled host or new host key:** still needs a CA signature and an authenticated
  channel for the new public key. The CA makes rotation invisible to clients, not free.
- **Expiry:** existing sessions are unaffected. New connections reject the expired cert and
  retry with the raw key, which silently succeeds if a plain line remains and fails closed
  under cert-only pinning. A host-local expiry check feeding Heimdall (warn at 45 days,
  fail at 14, and assert the certificate matches the live host key) is a separate
  HEIMDALL ticket.
- **Clock skew:** validity is checked on the client. A client clock far in the future gives
  false expiry; a host without a real-time clock can look "not yet valid" before time sync
  (the backdated start covers this).

## Rollback of a host change

**[host]** Remove the drop-in (`/etc/ssh/sshd_config.d/50-host-certificate.conf`), run
`sudo sshd -t`, then `sudo systemctl reload ssh`. Clients that still hold the plain
`known_hosts` line keep working, which is why those lines stay until every proof passes.

## Checks that ship with this runbook

- `scripts/host-boundary-audit.py --expect-host-certificate` adds the finding
  `ssh_host_certificate_not_configured` when `sshd -T` shows no `HostCertificate`, and always
  reports `host_certificate_count` (a number, never a path).
- `scripts/control-node-ssh-cutover.py operator ... --expected-ca-fingerprint SHA256:...`
  accepts a `@cert-authority` line in `known_hosts` in place of the host's own key
  ([cutover runbook](control-node-openssh-cutover.md)). A matching `@revoked` entry still blocks. It proves only that `known_hosts` trusts the CA for
  that name; it does not see the certificate, its principal or expiry, or the KRL, so the
  cert-only login in section 5 remains the proof. `host_certificate_count` likewise proves
  configuration, not a matching or unexpired certificate.
  The expected host-key fingerprint can be of any key type.

## Not covered here

The Heimdall expiry check (warn at 45 days, fail at 14, certificate matches the live host key)
is a separate ticket in the Heimdall project. User certificates are a separate CA and ticket.
Enrolling real hosts, creating the real CA and the private ledger are owner-attended work.
