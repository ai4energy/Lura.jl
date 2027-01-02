# ==============================================================================
# 示例 04：6 工质热物性 props（直算 + 双路符号反算 + 物理域护栏）与 PR 真实气体方程
# ==============================================================================
# 场景说明：
#   （1）调用 `props` 数值多重分发（支持字符串与 Symbol），零依赖计算全部 6 种内置参考工质
#       （water / air / co2 / r134a / ch4(methane) / nh3(ammonia)）的单相热物性；
#   （2）验证水蒸气饱和两相区（T, x）汽化潜热与热力学一致性 h_fg = T_sat * s_fg，
#       并演示水三相点（273.16 K）以下及超临界区干度的中文 DomainError 护栏拦截；
#   （3）调用 `props` 符号多重分发，完成两路工程热物性方程内反算：
#        - 过热蒸汽跨单位反算：已知 (h [kJ/kg], p [MPa]) 直接反算摄氏温度 T [degC]；
#        - 湿蒸汽两相区反算：已知汽轮机排汽 (T_sat [K], h [J/kg]) 直接反算干度 x；
#   （4）在 Julia 函数中用 Lura.Model 声明式构建 Peng-Robinson (PR) 真实气体状态方程，
#       沿超临界 CO₂ 320 K 等温压缩线（2 ~ 20 MPa）对比 PR 方程、理想气体与内核参考基准。
#
# 运行方式：
#   julia --project=. examples/04_fluid_props_and_pr_eos.jl
# ==============================================================================

using Lura
using Printf

println("="^78)
println("示例 04 · 6 工质热物性 props（直算 + 双路符号反算）+ PR 真实气体方程")
println("内置 6 种规范工质：", join(allowed_fluids(), ", "))
println("="^78)

# ------------------------------------------------------------------------------
# 部分 A：全部 6 种内置参考工质单相热物性查询表
# ------------------------------------------------------------------------------
println("\n【部分 A】6 种内置参考工质热物性查询（单相 T-p 状态，含绝热指数 γ = cp/cv 与声速 a）")
println("  工质         |  工况 (T [K], p [MPa])   |  密度 (kg/m³) |  比焓 (kJ/kg) | 比熵 (kJ/kg·K) |  cp (kJ/kg·K) |  γ=cp/cv | 声速 (m/s)")
println("  " * "-"^122)

cases = [
    ("water",   "水蒸气",    373.15, 0.101325),
    ("air",     "干燥空气",  300.00, 0.101325),
    ("co2",     "超临界CO₂", 320.00, 8.000000),
    ("r134a",   "R134a冷媒", 310.00, 1.200000),
    ("methane", "天然气CH₄", 300.00, 5.000000),
    ("ammonia", "工业氨NH₃", 320.00, 1.000000),
]

for (fluid, label, T_val, p_mpa) in cases
    p_pa = p_mpa * 1e6
    rho = props("rho", fluid; T=T_val, p=p_pa)
    h   = props("h",   fluid; T=T_val, p=p_pa)
    s   = props("s",   fluid; T=T_val, p=p_pa)
    cp  = props("cp",  fluid; T=T_val, p=p_pa)
    cv  = props("cv",  fluid; T=T_val, p=p_pa)
    a_s = props("a",   fluid; T=T_val, p=p_pa)
    gamma = cp / cv

    @assert isfinite(rho) && rho > 0.0
    @assert isfinite(h) && isfinite(s) && isfinite(cp) && cp > 0.0 && cv > 0.0
    @assert gamma > 1.0 && isfinite(a_s) && a_s > 0.0

    @printf("  %-10s |  %6.2f K, %8.4f MPa |  %12.3f |  %12.2f |  %13.4f |  %11.4f |  %7.3f | %9.2f\n",
        label, T_val, p_mpa, rho, h / 1e3, s / 1e3, cp / 1e3, gamma, a_s)
end

# 验证 Symbol 参数多重分发（props(:h, :water; ...) 与字符串调用完全一致）
@assert isapprox(props(:h, :water; T=373.15, p=101325.0), props("h", "water"; T=373.15, p=101325.0); atol=1e-9)

# ------------------------------------------------------------------------------
# 部分 B：水蒸气饱和两相区热力学一致性 + 物理域安全护栏
# ------------------------------------------------------------------------------
println("\n【部分 B】水蒸气常压饱和两相区热物性（T = 373.15 K）与物理域护栏")
const T_SAT = 373.15
h_f = props("h", "water"; T=T_SAT, x=0.0)
h_m = props("h", "water"; T=T_SAT, x=0.5)
h_g = props("h", "water"; T=T_SAT, x=1.0)
s_f = props("s", "water"; T=T_SAT, x=0.0)
s_g = props("s", "water"; T=T_SAT, x=1.0)
h_fg = h_g - h_f
s_fg = s_g - s_f
gibbs_rel_err = abs(h_fg - T_SAT * s_fg) / h_fg

@assert isapprox(h_m, 0.5 * (h_f + h_g); rtol=1e-4)
@assert 2200e3 < h_fg < 2300e3
@assert gibbs_rel_err < 1e-3

@printf("  饱和液比焓 h_f (x=0.0) = %8.2f kJ/kg | 饱和液比熵 s_f = %.4f kJ/(kg·K)\n", h_f / 1e3, s_f / 1e3)
@printf("  湿蒸汽比焓 h_m (x=0.5) = %8.2f kJ/kg\n", h_m / 1e3)
@printf("  饱和汽比焓 h_g (x=1.0) = %8.2f kJ/kg | 饱和汽比熵 s_g = %.4f kJ/(kg·K)\n", h_g / 1e3, s_g / 1e3)
@printf("  汽化潜热   h_fg        = %8.2f kJ/kg | T_sat·s_fg = %.2f kJ/kg (一致性偏差 %.4f%%)\n",
    h_fg / 1e3, (T_SAT * s_fg) / 1e3, gibbs_rel_err * 100.0)

# 验证全工质三相点以下与超临界区传干度均触发中文 DomainError 护栏（零 Rust crate:: 内部路径泄露）
for (desc, fn) in [
    ("water @ 200 K（低于三相点 273.16 K）", () -> props("h", "water"; T=200.0, p=101325.0)),
    ("water @ 700 K, x=0.5（超临界区无干度）", () -> props("h", "water"; T=700.0, x=0.5)),
    ("co2 @ 10 K（低于三相点 216.59 K，防极低温发散）", () -> props("h", "co2"; T=10.0, p=101325.0)),
    ("air @ 10 K（低于三相点 59.75 K，无内部路径泄露）", () -> props("h", "air"; T=10.0, p=101325.0)),
]
    caught = Ref(false)
    try
        fn()
    catch err
        msg = sprint(showerror, err)
        @assert err isa DomainError
        @assert !occursin("crate::", msg) "错误诊断不应透传底层 Rust 内部路径"
        println("  物理域护栏 [$(desc)]：已拦截 -> ", msg)
        caught[] = true
    end
    @assert caught[]
end

# ------------------------------------------------------------------------------
# 部分 C：符号 props(...) 双路反算 —— 单相跨单位 (h,p)->T[degC] & 两相 (T,h)->x
# ------------------------------------------------------------------------------
println("\n【部分 C】符号 props(...) 方程内双路热物性反算（tp 跨单位反算 + tx 两相干度反算）")

# 路 1：已知 1.0 MPa 过热蒸汽比焓 [kJ/kg]，直接反算摄氏温度 [degC]
const P_STEAM_MPA = 1.0
const T_TRUE_K    = 550.0
const T_TRUE_C    = T_TRUE_K - 273.15
const H_TARGET_KJ = props("h", "water"; T=T_TRUE_K, p=P_STEAM_MPA * 1e6) / 1e3

m_inv_tp = Model("SteamTempInverseDegC")
@parameters m_inv_tp begin
    p_st  = P_STEAM_MPA, unit = "MPa"
    h_tar = H_TARGET_KJ, unit = "kJ/kg"
end
@variables m_inv_tp begin
    T_st_C = 220.0, unit = "degC"
end
@equations m_inv_tp begin
    props("h", "water"; T=T_st_C, p=p_st) ~ h_tar
end

sol_tp = solve!(m_inv_tp; disp=false)
@assert sol_tp.ok
@assert isapprox(value(T_st_C), T_TRUE_C; atol=1e-3)
@printf("  [tp 跨单位反算] p = 1.0 MPa, h = %.2f kJ/kg => T = %.4f °C [真值 %.4f °C，误差 %.2e °C]\n",
    H_TARGET_KJ, value(T_st_C), T_TRUE_C, abs(value(T_st_C) - T_TRUE_C))

# 路 2：已知 373.15 K 湿蒸汽比焓 1800 kJ/kg，反算汽轮机排汽干度 x
const H_WET_J = 1800.0e3
const X_TRUE  = (H_WET_J - h_f) / h_fg

m_inv_tx = Model("WetSteamQualityInverse")
@parameters m_inv_tx begin
    T_sat_p = T_SAT,   unit = "K"
    h_wet_p = H_WET_J, unit = "J/kg"
end
@variables m_inv_tx begin
    x_dry = 0.5
end
@equations m_inv_tx begin
    props("h", "water"; T=T_sat_p, x=x_dry) ~ h_wet_p
end

sol_tx = solve!(m_inv_tx; disp=false)
@assert sol_tx.ok
@assert isapprox(value(x_dry), X_TRUE; atol=1e-3)
@assert isapprox(props("h", "water"; T=T_SAT, x=value(x_dry)), H_WET_J; rtol=1e-6)
@printf("  [tx 两相干度反算] T = %.2f K, h = %.1f kJ/kg => 干度 x = %.6f [理论线性插值 %.6f]\n",
    T_SAT, H_WET_J / 1e3, value(x_dry), X_TRUE)

# 演示 check(m) 在求解前自动预警符号物性初值落入非物理区
m_warn = Model("PropsInitWarningDemo")
@parameters m_warn begin
    p_w = 1.0,    unit = "MPa"
    h_w = 3000.0, unit = "kJ/kg"
end
@variables m_warn T_low = 200.0, unit = "K"
@equations m_warn props("h", "water"; T=T_low, p=p_w) ~ h_w
rep_warn = check(m_warn)
@assert any(w -> occursin("超出物理域", w) && occursin("273.16", w), rep_warn.warnings)
println("  [check(m) 初值预警] T_init=200 K 求解前已捕获预警：", first(split(rep_warn.warnings[1], '\n')))

# ------------------------------------------------------------------------------
# 部分 D：Peng-Robinson (PR) 真实气体状态方程 —— 超临界 CO₂ 等温线 + 高压 CH₄ 通用校验
# ------------------------------------------------------------------------------
const R_GAS = 8.314462618   # 通用气体常数 [J/(mol·K)]

function solve_pr_eos(
    T_op::Float64,
    P_mpa::Float64;
    M_mol::Float64,
    Tc::Float64,
    Pc::Float64,
    omega::Float64,
    Z_init::Float64=0.6,
    name::String="PengRobinsonEOS",
)
    P_op   = P_mpa * 1e6
    kappa  = 0.37464 + 1.54226 * omega - 0.26992 * omega^2
    alpha  = (1.0 + kappa * (1.0 - sqrt(T_op / Tc)))^2
    a_pr   = 0.45723553 * R_GAS^2 * Tc^2 / Pc * alpha
    b_pr   = 0.07779607 * R_GAS * Tc / Pc
    A_val  = a_pr * P_op / (R_GAS^2 * T_op^2)
    B_val  = b_pr * P_op / (R_GAS * T_op)
    rho_id = P_op * M_mol / (R_GAS * T_op)

    m_pr = Model(name)
    @parameters m_pr begin
        A_dim = A_val
        B_dim = B_val
    end
    # 无量纲密度比 rho_ratio = rho_pr / rho_ideal，与压缩因子 Z 同为 O(1) 量级，确保全压力段机器精度收敛
    @variables m_pr begin
        Z         = Z_init
        rho_ratio = 1.0 / Z_init
    end
    @equations m_pr begin
        Z^3 - (1.0 - B_dim) * Z^2 + (A_dim - 3.0 * B_dim^2 - 2.0 * B_dim) * Z - (A_dim * B_dim - B_dim^2 - B_dim^3) ~ 0.0
        rho_ratio * Z ~ 1.0
    end

    sol = solve!(m_pr; disp=false)
    @assert sol.ok "PR 真实气体方程在 $(P_mpa) MPa 求解失败"

    Z_sol   = value(Z)
    rho_sol = value(rho_ratio) * rho_id
    pr_res  = abs(Z_sol^3 - (1.0 - B_val) * Z_sol^2 + (A_val - 3.0 * B_val^2 - 2.0 * B_val) * Z_sol - (A_val * B_val - B_val^2 - B_val^3))
    return (Z=Z_sol, rho=rho_sol, rho_ideal=rho_id, residual=pr_res, elapsed_ms=sol.elapsed_ms)
end

println("\n【部分 D】Peng-Robinson (PR) 真实气体状态方程：CO₂ 320.0 K 等温压缩线（2 ~ 20 MPa）")
println("  压力 (MPa) |  Z (PR)  | 理想气体 (kg/m³) | PR 密度 (kg/m³) | 参考基准 (kg/m³) | 理想误差 | PR 误差 | 方程残差")
println("  " * "-"^104)

const T_ISO = 320.0
sweep_points = [
    (2.0,  0.90),
    (5.0,  0.75),
    (8.0,  0.55),
    (12.0, 0.35),
    (20.0, 0.45),
]

for (p_mpa, z0) in sweep_points
    r = solve_pr_eos(T_ISO, p_mpa; M_mol=0.0440098, Tc=304.1282, Pc=7.3773e6, omega=0.22394, Z_init=z0, name="PengRobinsonCO2")
    rho_ref = props("rho", "co2"; T=T_ISO, p=p_mpa * 1e6)
    err_id  = abs(r.rho_ideal - rho_ref) / rho_ref * 100.0
    err_pr  = abs(r.rho       - rho_ref) / rho_ref * 100.0

    @assert r.residual < 1e-9 "PR 三次方程残差过大：$(r.residual)"
    @assert 0.2 < r.Z < 1.0
    @assert err_pr < err_id

    @printf("  %8.1f   |  %6.4f  |     %10.2f   |    %10.2f   |     %10.2f   |  %6.2f%% | %5.2f%%  | %.2e\n",
        p_mpa, r.Z, r.rho_ideal, r.rho, rho_ref, err_id, err_pr, r.residual)
end

# 通用性验证：高压天然气 CH₄ (300 K, 15 MPa) PR 方程 vs 内置参考物性
r_ch4 = solve_pr_eos(300.0, 15.0; M_mol=0.0160425, Tc=190.564, Pc=4.5992e6, omega=0.01142, Z_init=0.82, name="PengRobinsonCH4")
rho_ch4_ref = props("rho", "ch4"; T=300.0, p=15.0e6)
err_ch4_id  = abs(r_ch4.rho_ideal - rho_ch4_ref) / rho_ch4_ref * 100.0
err_ch4_pr  = abs(r_ch4.rho       - rho_ch4_ref) / rho_ch4_ref * 100.0
@assert r_ch4.residual < 1e-10 && err_ch4_pr < err_ch4_id
@printf("  [CH₄ 补充] 300 K, 15.0 MPa | Z = %.4f | 理想 %.2f (误差 %.2f%%) vs PR %.2f (误差 %.2f%%) | 参考 %.2f kg/m³\n",
    r_ch4.Z, r_ch4.rho_ideal, err_ch4_id, r_ch4.rho, err_ch4_pr, rho_ch4_ref)

println("\n[PASS] 示例 04 全部校验通过（6 工质含 γ/声速 + 护栏/初值预警 + tp/tx 符号反算 + CO₂/CH₄ PR 方程）。")
