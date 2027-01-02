# esml-language 对照 · L5-instance：多设备并联实例化与混合出口计算
using Lura

m = Model("ParallelHeaters"; remote=false)
@parameters m begin
    T_in = 300.0
    Q1   = 100.0
    Q2   = 150.0
    mc   = 10.0
end
@variables m begin
    T1    = 310.0
    T2    = 315.0
    T_mix = 312.0
end
@equations m begin
    T1    ~ T_in + Q1 / mc
    T2    ~ T_in + Q2 / mc
    T_mix ~ 0.5 * (T1 + T2)
end
solve!(m; disp=false)
@assert isapprox(value(T_mix), 312.5; atol=1e-6)
println("[07_L5_instance_system] T1=", value(T1), " K, T2=", value(T2), " K -> T_mix=", value(T_mix), " K")
