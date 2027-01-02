# esml-language 对照 · L1-expr-equation：非线性代数方程与连续 ODE (D(y))
using Lura

# 1. 非线性代数方程：x^2 + x = 6 (x > 0 -> x = 2)
m1 = Model("NonlinearEq"; remote=false)
@variables m1 0.0 <= x <= 10.0, start = 1.5
@equations m1 x^2 + x ~ 6.0
solve!(m1; disp=false)
@assert isapprox(value(x), 2.0; atol=1e-5)

# 2. 连续微分方程：D(y) = -y / tau
m2 = Model("DecayODE"; remote=false)
@parameters m2 tau = 2.0 unit = "s"
@variables m2 y = 1.0
@equations m2 D(y) ~ -y / tau
solve!(m2; tspan=(0.0, 4.0), dt=0.1, disp=false)
@assert isapprox(value(y), exp(-2.0); atol=1e-2)
println("[03_L1_expr_equation] x = ", round(value(x); digits=4), ", y(4s) = ", round(value(y); digits=6))
