# esml-language 对照 · L7-partition：双级串联换热分区耦合
using Lura

m = Model("TwoStagePartition"; remote=false)
@parameters m begin
    T0  = 300.0
    dT1 = 40.0
    dT2 = 35.0
end
@variables m begin
    T1 = 320.0
    T2 = 360.0
end
@equations m begin
    T1 ~ T0 + dT1
    T2 ~ T1 + dT2
end
solve!(m; disp=false)
@assert isapprox(value(T2), 375.0; atol=1e-6)
println("[09_L7_partition_multi_unit] Stage1=", value(T1), " K -> Stage2=", value(T2), " K")
