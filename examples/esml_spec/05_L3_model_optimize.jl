# esml-language 对照 · L3-model：多机组二次经济调度优化模型
using Lura

m = Model("TwoUnitDispatch"; remote=false)
@parameters m load = 100.0
@variables m begin
    10.0 <= P1 <= 80.0, start = 50.0
    10.0 <= P2 <= 80.0, start = 50.0
end
@equations m P1 + P2 ~ load
@objective m Min 0.01 * P1^2 + 0.2 * P1 + 0.02 * P2^2 + 0.1 * P2
sol = solve!(m; disp=false)
@assert isapprox(value(P1) + value(P2), 100.0; atol=1e-3)
println("[05_L3_model_optimize] P1 = ", round(value(P1); digits=2), " MW, P2 = ", round(value(P2); digits=2), " MW")
