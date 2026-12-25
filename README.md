# Anteater contracts

The on-chain part of [Anteater](https://www.antstrategy.fun): `BurrowRouter`, the contract
that receives $ANTEATR trading fees on Base.

## Where fees go

Fees can arrive in ETH. The router wraps them to WETH before it uses them. Every token that lands in the router leaves in up to three parts:

1. **Ops cut.** A fixed share, at most 20%, set at deployment.
2. **Credit leg.** Swapped to USDC for holders' premium credit. The keeper picks the size per
   call; the contract caps it at 30% or less of what is left after the ops cut.
3. **The burrow.** Everything else is swapped to $ANTS and sent to the staker wallet, which
   locks it on [AntSeed](https://antseed.com).

$ANTS sent to the router directly goes to the staker with no cut. Anyone can trigger that
with `forward()`.

## What is fixed and what is trusted

| | |
| --- | --- |
| Immutable | staker, ops address, ops cut, credit address, credit ceiling, tokens, swap router |
| Owner | can change the keeper, approve swap paths and hand over ownership in two steps; cannot change any destination |
| Keeper | calls `eat` / `eatSplit`: picks when to swap, one of the approved Uniswap v3 paths and the slippage floor |

Swaps run only along paths the owner approved, and never without a slippage floor. The contract
does not check the floor against a price feed, so swap quality depends on the keeper. The staker is a plain wallet because AntSeed counts stake only for positions whose
owner can sign.

The contract is not upgradeable. It has not been audited by an outside firm.

## Addresses

Listed at launch on [the docs page](https://www.antstrategy.fun/docs/contracts). Until then,
any address that someone sends you is not ours.

## Build and test

```sh
git clone --recurse-submodules https://github.com/enzoonchain/anteater-contracts
cd anteater-contracts
forge build
BASE_RPC_URL=https://mainnet.base.org forge test   # runs on a Base mainnet fork
```

## Deploy

```sh
OWNER=0x.. KEEPER=0x.. STAKER=0x.. OPS=0x.. CREDIT_SINK=0x.. \
  forge script script/Deploy.s.sol --rpc-url base --broadcast --account <keystore>
```

Owner, keeper and staker must be three different wallets.

## Security

See [SECURITY.md](SECURITY.md). Licensed under [MIT](LICENSE).
