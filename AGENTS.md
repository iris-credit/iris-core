# iris-core agent guide

`CLAUDE.md` is a symlink to this file. It holds rules for changes in this repo; protocol behavior is in `src/` and `audits/AUDITOR_GUIDE.md`.

## Tooling

- CI pins Foundry v1.10.1 (`.github/workflows/test.yml`). Use the same version locally (`foundryup --install v1.10.1`): another version's `forge fmt` reformats files you didn't touch.

## Mainnet config

- Mainnet parameters (venues, markets, fee, fee recipient, bond LLTVs, BLM slope and intercept) live in `config/ethereum.json` and change only by PR. `script/SetConfig.s.sol` applies them and enforces that a non-zero fee needs a fee recipient first and that a BLM slope is non-zero (0 means unset); `Blm.setParams` itself rejects a slope or intercept at or above WAD.
- Iris is owned by the Timelock (48h delay; the Treasury Safe is its only proposer, executor and canceller). After the handoff, owner calls go through Timelock `schedule` / `execute` from the Safe, never a direct call.
- `enableBlm`, `enableBondLltv` and `enableData` have no disable counterpart: treat them as irreversible. `setOwner` is single-step: only ever to the Timelock. There is no pause: the enabled `Blm` takes any solver that posts the bond, so one solver's signing policy stops only its own quotes, and every owner call waits out the Timelock's 48h delay.
