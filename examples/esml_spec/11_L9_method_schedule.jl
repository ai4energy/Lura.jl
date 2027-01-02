# esml-language 对照 · L9-method-schedule：方程求解与结果核验
using Lura

m = Model("ScheduleCheck"; remote=false)
@parameters m a = 5.0
@variables m 0.5 <= x <= 10.0, start = 4.0
@equations m x^2 ~ a * x
sol = solve!(m; disp=false)
@assert isapprox(value(x), 5.0; atol=1e-5)
println("[11_L9_method_schedule] x = ", round(value(x); digits=4), " | ok = ", sol.ok)
