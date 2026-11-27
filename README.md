# Zlang

A statically typed, effect-inferred, embeddable application language. It aims for the simplicity of Lua, the algebraic effects of Koka, ML-style inference, and an engine designed for hot reload and near-native speed. It is implemented in Odin and designed for AI agents as first-class authors.

```
type User
    id: Int
    name: String
end

effect Users
    find(id: Int) -> User
end

fn greet(id)
    user = Users.find(id)
    "Hello, {user.name}"
end
-- zl sig:  fn greet : (Int) -> String ! {Users}

handler TestUsers: Users
    fn find(id) { id, name: "Ada" } end
end

fn main()
    print(handle greet(1) with TestUsers end)
end
```

- **Design:** [`spec/zlang-design.md`](spec/zlang-design.md). It starts with a challenge register covering every assumption.
- **How to write Zlang:** [`docs/idioms.md`](docs/idioms.md), also available as `zl idioms`.
- **What is implemented:** [`docs/status.md`](docs/status.md). The current build is a bootstrap slice: front end, type and effect inference, the T0 reference evaluator, and the agent tooling.

## Build and run

Requires the [Odin](https://odin-lang.org) compiler.

```
ODIN=odin ./build.sh
./bin/zl run examples/effects.zl
./bin/zl check examples/effects.zl --json    # structured diagnostics with fixes
./bin/zl sig examples/effects.zl             # inferred signatures, including effects
./bin/zl explain Z0307
tests/run.sh
```
