# esml-language 对照 · L2-discrete：上下界与不等式约束求解
using Lura

m = Model("BoundsConDemo"; remote=false)
@variables m begin
    1.0 <= x <= 5.0, start = 2.0
    0.0 <= y <= 5.0, start = 2.0
end
@equations m x + y >= 4.0
@objective m Min x^2 + 2.0 * y^2
sol = solve!(m; disp=false)
@assert isapprox(value(x) + value(y), 4.0; atol=1e-3)
println("[04_L2_discrete_bounds] x = ", round(value(x); digits=4), ", y = ", round(value(y); digits=4))
