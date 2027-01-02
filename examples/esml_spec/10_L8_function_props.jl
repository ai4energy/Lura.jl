# esml-language 对照 · L8-function：内置 6 工质热物性 props 查表
using Lura

h_water = props("h", "water"; T=373.15, p=101325.0)
rho_co2 = props("rho", "co2"; T=320.0, p=8.0e6)
@assert h_water > 400e3
@assert rho_co2 > 150.0
println("[10_L8_function_props] water h=", round(h_water/1e3; digits=2), " kJ/kg | CO2 rho=", round(rho_co2; digits=2), " kg/m3")
