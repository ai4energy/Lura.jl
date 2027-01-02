# esml-language 对照 · L0-type-unit：MPa 与 kPa 自动 to_si/from_si 换算及量纲校验
using Lura

m = Model("UnitConvertDemo"; remote=false)
P_in  = Param(m, 1.2;   name="P_in",  unit="MPa")
dP    = Param(m, 150.0; name="dP",    unit="kPa")
P_out = Var(m, 1.0;     name="P_out", unit="MPa")
Equation!(m, P_out ~ P_in - dP)

sol = solve!(m; disp=false)
@assert isapprox(value(P_out), 1.05; atol=1e-6)
println("[02_L0_type_unit] 1.2 MPa - 150 kPa = ", round(value(P_out); digits=4), " MPa")
