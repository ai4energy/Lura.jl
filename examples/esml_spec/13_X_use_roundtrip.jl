# esml-language 对照 · X-use：ESML v3.0 XML 导出与底层双态无损回环求解
using Lura

m = Model("ReuseDemo"; remote=false)
@parameters m k = 3.0
@variables m x = 1.0
@equations m x ~ 2.0 * k + 1.0

xml = to_xml(m)
@assert occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", xml)
esml_back = Lura.ffi_fmt(xml; to_xml=false)
res = Lura.ffi_run(esml_back)
@assert isapprox(Float64(res["observables"]["m.x"]), 7.0; atol=1e-6)
println("[13_X_use_roundtrip] XML <-> ESML-T roundtrip x = ", res["observables"]["m.x"], " OK")
