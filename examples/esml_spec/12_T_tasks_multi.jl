# esml-language 对照 · T-tasks：显式多任务（steady）ESML-T 执行
using Lura

m = Model("MultiTaskSpec"; remote=false)
@parameters m begin
    T_in = 300.0
    dT   = 45.0
end
@variables m T_out = 300.0
@equations m T_out ~ T_in + dT
sol = solve!(m; mode=:steady, disp=false)
@assert sol.ok && isapprox(value(T_out), 345.0; atol=1e-6)
println("[12_T_tasks_multi] steady task -> T_out = ", value(T_out), " K")
