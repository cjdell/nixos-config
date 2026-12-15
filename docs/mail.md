# Mail: how the space sends and receives it (measured 2026-12-15)

The one line: **the only mail the network sends is authentik's password-reset mail, it goes from services1 straight to Google's SMTP relay, `leighhack.org` mail is hosted at Google, and the internal mail server (`mx1`) is dead.** If you are adding a new thing that sends email, read this first: there is no shared mail infrastructure left to use, and the reset path works because of one network fact (the building's IPv6 range is Google-allowed), not because of a mail service the fleet owns.

## Receiving: Google hosts the domain

`leighhack.org`'s MX records point at Google (`aspmx.l.google.com`, plus `alt1`–`alt4.aspmx.l.google.com`), so anything addressed to `@leighhack.org` lands in a Google mailbox. These records, like the rest of the public zone, are hand-maintained in DigitalOcean — see `docs/router-and-dns.md`; nothing in this flake renders them.

The SPF record for the domain (`dig +short TXT _spf.leighhack.org`, read 2026-12-15) is:

```
v=spf1 ip4:81.187.223.123/32 ip4:81.187.195.16/29 ip6:2001:8b0:1d14::/48 ~all
```

Those are the building's AAISP ranges. The IPv6 half is the /48 that VLAN 225's addresses sit in (`common/vlans.nix`: `2001:8b0:1d14:225::/64`, and every `*.int` box gets its IPv6 from it), which is the range the operator has registered as allowed on the Google side. That single row is why password-reset mail from a LAN box delivers: when services1 talks to the relay, the relay sees a public address inside a range SPF says this building may send for.

## Sending: authentik to the relay, nothing else

The IdP stack on services1 (`machines/services1/services/authentik.nix`) is the only thing in the flake that touches SMTP. Its mail settings are the `AUTHENTIK_EMAIL__*` keys in the sops-rendered env file (`/run/secrets/authentik_env_file`, never printed — reference by name): host `smtp-relay6.gmail.com`, port `465` (SSL), **no username and no password**, from `authentik@leighhack.org`.

Two facts about the relay worth knowing before "fixing" this:

- Google's SMTP relay **has no `AUTH` command**. It trusts the source network. An auth attempt against it drops the connection mid-handshake (measured 2026-12-15: a test with empty credentials died with `Connection unexpectedly closed` at the AUTH step). Django/authentik does not send AUTH when the username is empty, which is the correct shape here — do not add credentials.
- services1 egresses over IPv6 (the relay name resolves AAAA first) from `2001:8b0:1d14:225::20` / `2001:8b0:1d14:225:d::1020` — inside the SPF-listed /48. If the building ever changes IPv6 provider, this is the row to update in the DO zone first, or reset mail breaks.

**Verify the whole path without printing any secret** (this is exactly what authentik does — SSL, no auth, same From):

```bash
getent hosts smtp-relay6.gmail.com
sudo python3 -c '
import smtplib, email.mime.text
env = dict(l.strip().split("=",1) for l in open("/run/secrets/authentik_env_file") if "=" in l)
s = smtplib.SMTP_SSL(env["AUTHENTIK_EMAIL__HOST"], int(env["AUTHENTIK_EMAIL__PORT"]), timeout=15)
s.sendmail(env["AUTHENTIK_EMAIL__FROM"], ["cjdell@gmail.com"], email.mime.text.MIMEText("test").as_string())
s.quit()'
```

An empty result dict means the relay accepted the message for the recipient. A real end-to-end test-send was confirmed received on 2026-12-15. To test the actual reset flow, use the forgot-password page at `id.int.leighhack.org`; the mail is the worker container's job (`podman logs authentik-worker` if it ever stops arriving).

## What `mx1` was, and why nothing uses it

VM 107 on monster1 (`docs/monster-proxmox.md`) was the internal mail server. It had already been off for months before being formally retired on 2026-12-15 (`qm stop 107` + `onboot: 0`). The only sender that ever depended on it was `apps1`, whose postfix `relayhost` names a host that no longer resolves — so apps1 sends no mail, and nothing expects it to. The VM and its 16 GB qcow2 are still on `nas2-nfs`; deleting them is open in `docs/follow-ups.md` alongside VM 128's.

No other service in the fleet sends mail: Slack bot, Home Assistant notifications, gatus, and the night audit all use their own channels, and `grep -l smtp` across `machines/` and `common/` names exactly one file — `machines/services1/services/authentik.nix`.
