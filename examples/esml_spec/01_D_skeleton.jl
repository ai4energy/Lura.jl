# esml-language 对照 · D-skeleton：ESML v3.0 文档骨架、ESML-T 与规范 XML 双态互转
using Lura

m = Model("SkeletonDemo"; remote=false)
@parameters m begin
    T_in = 300.0
    dT   = 25.0
end
@variables m T_out = 300.0
@equations m T_out ~ T_in + dT

sol = solve!(m; disp=false)
xml = to_xml(m)
@assert isapprox(value(T_out), 325.0; atol=1e-6)
@assert occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", xml)
println("[01_D_skeleton] T_out = ", value(T_out), " K | xmlns OK")
