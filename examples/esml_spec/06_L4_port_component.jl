# esml-language 对照 · L4-port：ESML v3.0 物理端口（port）模型结构校验与运行
using Lura

esml_src = """
esml PortDemo version "3.0"

model HeaterBlock {
  param m_dot : Real = 2.0
  param cp : Real = 4.186
  param T_in : Real = 300.0
  param T_out : Real = 350.0
  var Q_kw : Real init 400.0
  eq energy : Q_kw = m_dot * cp * (T_out - T_in)
}

system S {
  inst htr : HeaterBlock
}

task steady_check : steady (system=S) {
  obs htr.Q_kw
}
"""
res = Lura.ffi_run(esml_src)
q = Float64(res["observables"]["htr.Q_kw"])
@assert isapprox(q, 418.6; atol=1e-4)
println("[06_L4_port_component] Heater Q_kw = ", round(q; digits=2), " kW")
