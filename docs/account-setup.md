# Account QR codes and setup files

How to give someone a Medut account as a QR code, a file or a line of text,
and exactly how the app reads it. The parser is
`SipAccountConfig.parseProvisioning` in `lib/core/accounts.dart`, and
`test/core_test.dart` checks that every example on this page parses.

## Where the app reads them

- **Sign-in screen**, under *Or set up from what your admin sent*: *Scan QR*,
  *Import file* (`.json` or `.txt`, UTF-8) or *Paste*.
- **Edit account**: the same three, plus *JSON*, which shows the account in
  this format to read, copy or edit.

The same text works in all of them. Two forms are accepted:

1. **Account JSON**: a JSON object, the Medut-SDK account format. It can hold
   every connection setting.
2. **SIP URI**: `sip:user:password@host:port;transport=tls`. It is short
   enough to type, but it has no web link, encryption, ICE or TURN.

Anything else shows *That isn't a SIP account*.

## A server on another port

When the PBX does not listen on the usual port (5060 for UDP and TCP, 5061
for TLS), put the port after the server in the SIP address:
`100@pbx.example.com:5162`. That works in the sign-in address and in *User*
in Edit account, which spreads it over *User*, *Server* and *Port* when you
leave the page. *Server* also takes `pbx.example.com:5162`, and *Port* in
*Connection* sets it on its own. A port written in the address wins over the
*Port* field. With *Auto* on the sign-in screen, every check (TLS, TCP, UDP,
WebSocket) uses that one port. A web link carries its own port:
`wss://pbx.example.com:8089/ws`.

## What happens after reading

**On the sign-in screen**, the form is filled in, then:

- With a password, a verified TLS or WSS import signs in immediately.
  Other imports ask for confirmation before automatic registration.
  Without a password, enter it and review the settings before signing in.
- An explicit JSON `transport` field or SIP URI parameter selects the transport.
  A WebSocket URL selects its own scheme if transport is omitted.
  SDES requires TLS or WSS. Use brackets around IPv6 literals with a port.
- Otherwise the transport is *Auto*. Medut checks TLS, TCP, UDP and secure
  WebSocket at once and keeps the first one that registers.
- For WebSocket, it tries the port in `uri` with `/ws`, `/sip-ws` and `/`. If
  there is no port, it tries 443 (`/ws`, `/sip-ws`, `/`), 8089 (`/ws`), 7443
  (`/`) and 8443 (`/ws`).
- When it finds a WebSocket server, it turns on DTLS-SRTP and ICE by itself.

**In Edit account**, the fields are filled in, and nothing connects until you
tap *Save*, which tests the connection first. Import keeps the account's own
DTMF mode, voicemail code, dial prefix, + replacement, custom headers, PBX
type and status codes, recording and push settings.

## JSON fields

Only `uri` is required. Unknown fields are ignored. Field names are case
sensitive.

| Field | Type | Default | What it does |
|---|---|---|---|
| `uri` | string | required | `user@host` or `user@host:port`. A `sip:` or `sips:` in front is allowed. |
| `password` | string | `""` | Leave it out to have the app ask for it. |
| `name` | string | `display_name`, then the host | Account label in the app. |
| `display_name` | string | `""` | Caller name the other side sees. |
| `transport` | string | `udp`, or *Auto* on the sign-in screen when left out | `udp`, `tcp`, `tls`, `ws` or `wss` (any case). |
| `server_url` | string | `""` | The web link. **Required** for `ws` and `wss`: `wss://host:port/path`. |
| `auth_user` | string | the user in `uri` | Authentication user, when it differs from the extension. |
| `outbound_proxy` | string | `""` | For example `sip:proxy.example.com;lr`. |
| `media_enc` | string | `none` | `sdes` (or `srtp`) or `dtls_srtp` (or `dtls`). Used only over `tls`, `ws` and `wss`; over UDP and TCP calls stay unencrypted. |
| `ice_enabled` | boolean | `false` | ICE for NAT. On the sign-in screen, ICE with no STUN server uses `stun:stun.l.google.com:19302`. |
| `stun_server` | string | `""` | `stun:host:port`. |
| `turn_server` | string | `""` | `turn:host:port`. Used only with ICE on. |
| `turn_user`, `turn_pass` | string | `""` | TURN credentials. |
| `verify_tls` | boolean | `true` | Check the server's certificate over `tls` and `wss`, for this account only. `false` accepts a self-signed certificate or one for another host name; use it only for a test server. |

Things that break a JSON payload:

- **Wrong types.** Booleans must be `true` / `false` and lists must be lists.
  A string `"true"` or `"5061"` makes the whole payload invalid.
- **No `@` in `uri`.** Without it there is no account.
- **WebSocket without `server_url`.** The importer requires a matching
  `ws://` or `wss://` URL with a host.
- **WebSocket without DTLS and ICE.** A WebRTC server needs both, so write
  them in. With a fixed transport the app does not add them by itself.

Not in this format, so set them in the app after import: voicemail code, dial
prefix, + replacement, custom SIP headers, PBX type and status codes, DTMF
mode, per-account recording, and push.

**Codecs are not per account.** `audio_codecs` and `audio_codec` are ignored.
Every account uses the order set in *Settings > Advanced call settings >
Codecs*, which is G.711 A-law, G.711 µ-law, then Opus by default. An account
on a web link (`ws` / `wss`) puts Opus first, then the rest in that order.

## Examples

**Minimal.** The app finds the connection by itself, which is the right
choice for most PBXs:

```json
{"uri": "201@pbx.example.com", "password": "secret"}
```

**No password.** Safe to print or post, because the app asks for the
password:

```json
{"name": "Office", "uri": "201@pbx.example.com"}
```

**TLS on 5061 with SRTP**, for Asterisk, FreeSWITCH or 3CX with TLS:

```json
{
  "name": "Office",
  "uri": "201@pbx.example.com:5061",
  "password": "secret",
  "display_name": "Sara",
  "transport": "tls",
  "media_enc": "sdes"
}
```

**WebRTC (secure WebSocket)**, for example an Asterisk with `res_pjsip`
WebSocket on 8089:

```json
{
  "name": "Office (WebRTC)",
  "uri": "201@pbx.example.com",
  "password": "secret",
  "transport": "wss",
  "server_url": "wss://pbx.example.com:8089/ws",
  "media_enc": "dtls_srtp",
  "ice_enabled": true,
  "stun_server": "stun:stun.l.google.com:19302"
}
```

**Behind a strict NAT, with TURN:**

```json
{
  "uri": "201@pbx.example.com:5061",
  "password": "secret",
  "transport": "tls",
  "media_enc": "sdes",
  "ice_enabled": true,
  "stun_server": "stun:turn.example.com:3478",
  "turn_server": "turn:turn.example.com:3478",
  "turn_user": "medut",
  "turn_pass": "turn-secret"
}
```

**Carrier or SBC**, with a separate authentication user and an outbound
proxy:

```json
{
  "uri": "+20225550100@sip.carrier.example",
  "password": "secret",
  "auth_user": "acct-55501",
  "outbound_proxy": "sip:sbc.carrier.example;lr",
  "transport": "udp"
}
```

**A SIP URI**: `sip:USER[:PASSWORD]@HOST[:PORT][;transport=udp|tcp|tls]`.

```text
sip:201:secret@pbx.example.com
sip:201@pbx.example.com:5061;transport=tls
sip:201:p%40ss@pbx.example.com:5080;transport=tcp
```

- Percent-encode `@` and `:` in the user, and `@` in the password (`p@ss`
  becomes `p%40ss`).
- `sips:` selects TLS automatically. An explicit insecure transport is rejected.
- For `sip:` with no `;transport=`, the sign-in screen uses *Auto*.
- The account is named after the host. Other parameters are ignored.

## What the app exports

*Share as QR code* (the QR icon in Edit account) and the *JSON* view write
this format. The optional keys (`server_url`, `auth_user`,
`outbound_proxy`, `stun_server`, `turn_*`) are left out when empty. Because
`transport` is always written, a shared code always uses that exact
transport:

```json
{
  "name": "Office",
  "uri": "201@pbx.example.com:5061",
  "password": "secret",
  "display_name": "Sara",
  "transport": "tls",
  "media_enc": "sdes",
  "ice_enabled": false,
  "verify_tls": true
}
```

## Making a QR code

Put the JSON or the SIP URI in the QR code as plain text. Any QR generator
works. From a terminal:

```bash
qrencode -o account.png "$(cat account.json)"
```

A code or file with a password is as sensitive as the password itself. For
codes you print or send to many people, leave the password out: Medut asks
for it.
