# iris-core agent guide

`CLAUDE.md` is a symlink to this file. It holds rules for changes in this repo; protocol behavior is in `src/` and `audits/AUDITOR_GUIDE.md`.

## Tooling

- CI pins Foundry v1.7.1 (`.github/workflows/test.yml`). Use the same version locally (`foundryup --install v1.7.1`): another version's `forge fmt` reformats files you didn't touch.

## Mainnet config

- Mainnet parameters (venues, markets, fee, fee recipient, bond LLTVs, BLM slope and intercept) live in `config/ethereum.json` and change only by PR. `script/SetConfig.s.sol` applies them and enforces: a non-zero fee needs a fee recipient first, a BLM slope is non-zero (0 means unset) and slope and intercept are below WAD.
- Iris is owned by the Timelock (48h delay; the Treasury Safe is its only proposer, executor and canceller). After the handoff, owner calls go through Timelock `schedule` / `execute` from the Safe, never a direct call.
- `enableBlm`, `enableBondLltv` and `enableData` have no disable counterpart: treat them as irreversible. `setOwner` is single-step: only ever to the Timelock. There is no pause; the only brake is the solver's signing policy.
