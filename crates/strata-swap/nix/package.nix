{
  lib,
  rustPlatform,
}:

# The model-selecting shim in front of the Strata lane fleet. Ported from
# hosts/zen3-nixos/ai/strata-swap.py line-for-line (that file stays in the
# repo as the legacy reference); see docs/strata.md for the whole contract.
#
# Dependencies: serde/serde_json (preserve_order + arbitrary_precision — Python
# dict key order and arbitrary-size ints are observable in /v1/models and the
# alias body rewrite), httparse (response
# head type only; header blocks are parsed by hand in httputil.rs for
# verbatim names/values), libc (poll()/recv(MSG_PEEK)/shutdown(SHUT_RDWR) on
# the client socket during proxy cancellation, plus SO_REUSEADDR before
# bind). No reqwest/hyper — the cancel path needs raw-socket shutdown
# semantics that a pooled HTTP client cannot express.
rustPlatform.buildRustPackage {
  pname = "strata-swap";
  version = "0.1.0";

  src = lib.cleanSource ../.;

  cargoHash = "sha256-/Db76B0KDVTr+UF+MRASU3D9w4q+Nb25Vy0xikKTzbo=";

  # The unit tests are the dev-time gate (`cargo test` in the meter-relay
  # dev shell); the live smoke test against the Python shim is the deploy
  # gate. Same posture as meter-relay-rs.
  doCheck = false;

  meta = with lib; {
    description = "Strata model-selection shim: advertise all engines, exact-match routing, swap-with-rollback";
    mainProgram = "strata-swap";
    platforms = platforms.linux;
  };
}
