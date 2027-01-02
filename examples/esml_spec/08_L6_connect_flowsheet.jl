# esml-language 对照 · L6-connect：朗肯循环 4 状态点串联能量平衡
using Lura

m = Model("RankineConnect"; remote=false)
@parameters m begin
    m_dot   = 2.0
    h1      = 125.7e3
    w_pump  = 1.125e3
    h3      = 3106.0e3
    dh_iso  = 400.0e3
    eta_t   = 0.85
end
@variables m begin
    h2    = 127.0e3
    h4    = 2766.0e3
    W_net = 600.0e3
end
@equations m begin
    h2    ~ h1 + w_pump
    h4    ~ h3 - eta_t * dh_iso
    W_net ~ m_dot * ((h3 - h4) - w_pump)
end
solve!(m; disp=false)
@assert isapprox(value(W_net), 677.75e3; atol=1e2)
println("[08_L6_connect_flowsheet] Rankine W_net = ", round(value(W_net) / 1e3; digits=2), " kW")
