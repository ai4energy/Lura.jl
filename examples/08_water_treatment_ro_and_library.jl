# ==============================================================================
# 示例 08：水处理反渗透（RO）脱盐与好氧曝气池 + 多重分发建模 + 标准库联调
# ==============================================================================
# 所属行业：水处理与膜分离工程（Ai4Energy ESML v3.0.1 · 08-water-treatment）
# 维护团队：Ai4Energy · 数智能源研究组（西安交通大学 绿色氢电全国重点实验室 / 新能源科学技术与工程学院）
#
# 场景与核心演示能力：
#   （1）纯正 Julia 多重分发水处理单元族（`AbstractWaterUnit`）：
#       统一分派 `build_water_model(::RoDesalinationSpec)`、`build_water_model(::AerationBasinSpec)`
#       与 `evaluate_kpis(::AbstractWaterUnit, ...)`；
#   （2）海水反渗透（RO）脱盐膜组件全耦合溶解-扩散机理求解：
#       - 联立 ASTM D4516 / Arrhenius 水温修正（TCF）、薄膜理论浓差极化（β_cp）、van 't Hoff 渗透压、
#         PX 等压能量回收比能耗（SEC [kWh/m³]）与热力学第二定律可逆最小分离功效率（η_thermo）；
#       - 零重建 `set_value!` 扫描 5 °C 冬季冷水至 35 °C 夏季海水及 5.5 ~ 7.5 MPa 压力谱；
#       - 演示 `OptimizeTask` 最小化单位产水净电耗（SEC）同时严守结垢回收率上限（<= 50%）与承压上限（<= 8.3 MPa）；
#   （3）市政污水处理厂 IWA ASM1 好氧曝气池动态仿真与三廊道鼓风曝气负荷优化：
#       - 2 小时 COD/氨氮/溶解氧（DO）耦合动态 ODE 与 GB 18918 一级 A 达标校核；
#       - 使用 `LuraAxisArray`（`[:lane_A, :lane_B, :lane_C]`）+ `LinearAlgebra.dot` + `@constraints`
#         优化三廊道鼓风机供氧分配并验证有界 KKT 条件；
#   （4）Ai4Energy 标准组件库（`08-water-treatment`）实跑联调与跨模型精度交叉校核：
#       - 校验运行库 SHA-256（`Lura.Library.verify_runtime_sha256()`）；
#       - 自动接入 `ESML_LIBRARY_PATH` / 缓存中的 `08-water-treatment` 社区库，实跑
#         `RoMembraneModule`（4 工况）与 `ActivatedSludgeAerationBasin`（2 工况），
#         并与原生 Julia `Lura.Model` 算例执行同工况数值交叉校核；
#       - 无外部标准库时自动启用临时自包含目录，离线无报错走通全套 `Lura.Library` 与 `.esmlx` / 远端路由测试。
#
# 运行方式：
#   # 独立离线运行（零外部路径依赖）
#   julia --project=. examples/08_water_treatment_ro_and_library.jl
#
#   # 接入 Ai4Energy 标准组件库全量联调（需先执行 Lura.Library.fetch("3.0.1") 或设置 ESML_LIBRARY_PATH）
#   ESML_LIBRARY_PATH=/path/to/esml-libraries julia --project=. examples/08_water_treatment_ro_and_library.jl
# ==============================================================================

using Lura
using LinearAlgebra
using Printf

println("="^80)
println("示例 08 · 水处理反渗透（RO）脱盐与好氧曝气池 + 多重分发 + 08-water-treatment 联调")
println("内置 ESML 引擎：", engine_version(), " | C-ABI ", abi_version(), " | 运行库：", runtime_filename())
println("="^80)

const ESML_V3_NS = "xmlns=\"https://www.ai4energy.cn/esml/v3\""
const R_GAS_SI   = 8.314462618
const M_NACL_SI  = 0.05844

# ==============================================================================
# 1. 多重分发水处理单元抽象层（AbstractWaterUnit）
# ==============================================================================
abstract type AbstractWaterUnit end

struct RoDesalinationSpec <: AbstractWaterUnit
    name::String
    Q_f::Float64       # 进水体积流量 [m³/s]（9.0 m³/h = 2.5e-3 m³/s）
    C_f::Float64       # 进水含盐量 [kg/m³]（海水 35.0 g/L）
    P_f_mpa::Float64   # 高压进水压力 [MPa]（设计 6.2 MPa）
    T_op_C::Float64    # 进水温度 [°C]（设计 25.0 °C）
    A_m::Float64       # 6 芯 8040 膜壳有效膜面积 [m²]
    A_w::Float64       # 25 °C 水渗透系数 [m/(s·Pa)]
    B_s::Float64       # 25 °C 盐透过系数 [m/s]
    k_mt::Float64      # 边界层传质系数 [m/s]
    eta_pump::Float64  # 高压进料泵效率 [-]
    eta_erd::Float64   # PX 等压能量回收装置效率 [-]
end

struct AerationBasinSpec <: AbstractWaterUnit
    name::String
    V_tank::Float64    # 曝气池有效容积 [m³]
    Q_in::Float64      # 进水流量 [m³/s]
    S_s_in::Float64    # 进水易降解 COD [kg/m³] (0.30 = 300 mg/L)
    S_nh_in::Float64   # 进水氨氮 NH4-N [kg/m³] (0.035 = 35 mg/L)
    S_o_set::Float64   # 溶解氧 DO 设定值 [kg/m³] (0.0020 = 2.0 mg/L)
    sae_air::Float64   # 鼓风机标准氧转移效率 [kgO2/J]
end

# 统一多重分发构建函数：反渗透膜组件稳态溶解-扩散模型
function build_water_model(spec::RoDesalinationSpec; backend::AbstractBackend=LocalBackend())
    m = Model(spec.name; backend=backend)

    # 使用工程无量纲与 MPa/kW 统一量级（O(1)），保障非线性牛顿求解达到机器精度
    @parameters m begin
        Q_f_L_s   = spec.Q_f * 1e3         # 进水流量 [L/s] (= 2.5 L/s)
        C_f       = spec.C_f               # 进水盐度 [g/L = kg/m³]
        P_f_mpa   = spec.P_f_mpa           # 进水压力 [MPa]
        P_p_mpa   = 0.101325               # 产水侧压力 [MPa]
        P_0_mpa   = 0.101325               # 环境参考压力 [MPa]
        dP_ch_mpa = 0.15                   # 膜壳流道压损 [MPa]
        T_op_K    = spec.T_op_C + 273.15   # 水温 [K]
        T_ref_K   = 298.15                 # 25 °C 基准温度 [K]
        U_tcf_w   = 2640.0                 # ASTM D4516 水渗透温度活化能 [K]
        U_tcf_s   = 2900.0                 # 盐透过温度活化能 [K]
        A_m       = spec.A_m               # 膜面积 [m²]
        A_w_mpa   = spec.A_w * 1e6         # 水渗透系数 [m/(s·MPa)]
        B_s       = spec.B_s               # 盐透过系数 [m/s]
        k_mt      = spec.k_mt              # 边界层传质系数 [m/s]
        vh_mpa    = 2.0 * R_GAS_SI / M_NACL_SI / 1e6   # van 't Hoff 系数 [MPa/(K·kg/m³)]
        η_pump    = spec.eta_pump
        η_erd     = spec.eta_erd
    end

    @variables m begin
        u_cf     = 0.905    # 浓缩倍数参数化变量 cf_brine = 1 + u_cf^2 >= 1
        C_p      = 0.35     # 产水含盐量 [g/L]
        β_cp     = 1.16     # 浓差极化因子 [-]
        ndp_mpa  = 1.22     # 净驱动压 NDP [MPa]
        sec_kwh  = 2.69     # 单位产水净电耗 SEC [kWh/m³]
        η_thermo = 0.40     # 第二定律最小分离功热力学效率 [-]
    end

    @expressions m begin
        tcf_w    = exp(U_tcf_w * (1.0 / T_ref_K - 1.0 / T_op_K))
        tcf_s    = exp(U_tcf_s * (1.0 / T_ref_K - 1.0 / T_op_K))
        A_w_eff  = A_w_mpa * tcf_w
        B_s_eff  = B_s * tcf_s
        cf_brine = 1.0 + u_cf * u_cf
        recovery = 1.0 - 1.0 / cf_brine
        Q_c_L_s  = Q_f_L_s / cf_brine
        Q_p_L_s  = Q_f_L_s - Q_c_L_s
        J_w      = (Q_p_L_s * 1e-3) / A_m
        C_c      = cf_brine * (C_f - recovery * C_p)
        C_b      = 0.5 * (C_f + C_c)
        C_m      = β_cp * C_b
        π_f      = vh_mpa * T_op_K * C_f
        π_m      = vh_mpa * T_op_K * C_m
        π_p      = vh_mpa * T_op_K * C_p
        salt_rej = 1.0 - C_p / C_f
        P_pump_kw = Q_f_L_s * (P_f_mpa - P_0_mpa) / η_pump
        P_erd_kw  = η_erd * Q_c_L_s * (P_f_mpa - dP_ch_mpa - P_0_mpa)
        P_net_kw  = P_pump_kw - P_erd_kw
        W_min_kw  = Q_f_L_s * (π_f * log(cf_brine) - recovery * π_p)
    end

    @equations m begin
        ndp_mpa       ~ P_f_mpa - 0.5 * dP_ch_mpa - P_p_mpa - (π_m - π_p)
        J_w / A_w_eff ~ ndp_mpa   # 压力量纲 O(1 MPa) 无量纲化闭合，避免 1e-6 m/s 量级残差早停
        C_p           ~ (B_s_eff * C_m) / (J_w + B_s_eff)
        β_cp          ~ exp(J_w / k_mt)
        sec_kwh       ~ (P_net_kw / (Q_p_L_s * 3.6))
        η_thermo      ~ W_min_kw / P_net_kw
    end

    add_task!(m, SteadyTask("ro_steady"))
    return (
        model = m,
        params = (P_f_mpa=P_f_mpa, T_op_K=T_op_K, C_f=C_f),
        vars = (u_cf=u_cf, C_p=C_p, β_cp=β_cp, ndp_mpa=ndp_mpa, sec_kwh=sec_kwh, η_thermo=η_thermo),
        exprs = (tcf_w=tcf_w, recovery=recovery, Q_p_L_s=Q_p_L_s, Q_c_L_s=Q_c_L_s, C_c=C_c, salt_rej=salt_rej, P_net_kw=P_net_kw, W_min_kw=W_min_kw),
    )
end

# 统一多重分发构建函数：IWA ASM1 活性污泥好氧曝气池动态模型
function build_water_model(spec::AerationBasinSpec; backend::AbstractBackend=LocalBackend())
    m = Model(spec.name; backend=backend)

    @parameters m begin
        V_tank   = spec.V_tank
        Q_in     = spec.Q_in
        tau_hrt  = spec.V_tank / spec.Q_in, unit = "s"  # 水力停留时间 HRT (= 20000 s = 5.56 h)
        tau_s    = 1.0,                     unit = "s"  # 速率时间基准 [s]（严格满足 ESML der() 时间量纲）
        tau_hr   = 3600.0,                  unit = "s"  # 小时换算时间基准 [s/h]
        S_s_in   = spec.S_s_in
        S_nh_in  = spec.S_nh_in
        S_o_in   = 0.0005
        X_h      = 2.00
        X_a      = 0.065
        mu_H_max = 6.944e-5
        mu_A_max = 9.259e-6
        K_s      = 0.020
        K_nh     = 0.0010
        K_oh     = 0.0002
        K_oa     = 0.0004
        Y_h      = 0.67
        Y_a      = 0.24
        i_xb     = 0.086
        b_H      = 7.176e-6
        f_end    = 0.33
        S_o_sat  = 0.0085
        S_o_set  = spec.S_o_set
        kLa_base = 0.0025
        kLa_min  = 0.0004
        kLa_max  = 0.0065
        kLa_eps  = 1.0e-6
        Kp_do    = 1.80
        sae_air  = spec.sae_air
    end

    @variables m begin
        S_s   = 0.015    # 出水易生物降解 COD [kg/m³]
        S_nh  = 0.008    # 出水氨氮 NH4-N [kg/m³]
        S_o   = 0.0016   # 溶解氧 DO [kg/m³]
        E_kwh = 0.0      # 鼓风机累计电耗 [kWh]
    end

    @expressions m begin
        r_H     = mu_H_max * (S_s / (K_s + S_s)) * (S_o / (K_oh + S_o)) * X_h
        r_A     = mu_A_max * (S_nh / (K_nh + S_nh)) * (S_o / (K_oa + S_o)) * X_a
        kLa_cmd = kLa_base + Kp_do * (S_o_set - S_o)
        kLa     = 0.5 * (kLa_min + kLa_max + sqrt((kLa_cmd - kLa_min)^2 + kLa_eps^2) - sqrt((kLa_cmd - kLa_max)^2 + kLa_eps^2))
        otr     = V_tank * kLa * (S_o_sat - S_o)
        P_kw    = (otr / sae_air) / 1000.0
        eta_cod = (S_s_in - S_s) / S_s_in
        eta_nh4 = (S_nh_in - S_nh) / S_nh_in
    end

    @equations m begin
        D(S_s)   ~ (S_s_in - S_s) / tau_hrt - (r_H / Y_h) / tau_s
        D(S_nh)  ~ (S_nh_in - S_nh) / tau_hrt - (r_A / Y_a + i_xb * r_H) / tau_s
        D(S_o)   ~ (S_o_in - S_o) / tau_hrt + (kLa * (S_o_sat - S_o) - ((1.0 - Y_h) / Y_h) * r_H - ((4.57 - Y_a) / Y_a) * r_A - f_end * b_H * X_h) / tau_s
        D(E_kwh) ~ P_kw / tau_hr
    end

    add_task!(m, SimulateTask("aeration_2h"; tspan=(0.0, 7200.0), dt=36.0))
    return (
        model = m,
        params = (S_s_in=S_s_in, S_nh_in=S_nh_in, S_o_set=S_o_set),
        vars = (S_s=S_s, S_nh=S_nh, S_o=S_o, E_kwh=E_kwh),
        exprs = (P_kw=P_kw, eta_cod=eta_cod, eta_nh4=eta_nh4, kLa=kLa, otr=otr),
    )
end

# 统一多重分发 KPI 评估函数
function evaluate_kpis(spec::RoDesalinationSpec, b, sol::SolveResult)
    rec   = value(b.exprs.recovery)
    rej   = value(b.exprs.salt_rej)
    Qp    = value(b.exprs.Q_p_L_s)
    Qc    = value(b.exprs.Q_c_L_s)
    Cp    = value(b.vars.C_p)
    Cc    = value(b.exprs.C_c)
    w_err = abs((Qp + Qc) - spec.Q_f * 1e3)
    s_err = abs((Qp * Cp + Qc * Cc) - spec.Q_f * 1e3 * b.params.C_f.val)
    return (
        ok = sol.ok && w_err < 1e-9 && s_err < 1e-9 && 0.0 < value(b.vars.η_thermo) < 1.0,
        recovery = rec,
        salt_rejection = rej,
        sec_kwh = value(b.vars.sec_kwh),
        beta_cp = value(b.vars.β_cp),
        eta_thermo = value(b.vars.η_thermo),
        water_err = w_err,
        salt_err = s_err,
    )
end

function evaluate_kpis(::AerationBasinSpec, b, sol::SolveResult)
    cod_mgL = value(b.vars.S_s) * 1e3
    nh4_mgL = value(b.vars.S_nh) * 1e3
    do_mgL  = value(b.vars.S_o) * 1e3
    grade1a = (cod_mgL <= 50.0) && (nh4_mgL <= 5.0) && (do_mgL >= 1.0)
    return (
        ok = sol.ok && grade1a,
        cod_mgL = cod_mgL,
        nh4_mgL = nh4_mgL,
        do_mgL = do_mgL,
        eta_cod = value(b.exprs.eta_cod),
        eta_nh4 = value(b.exprs.eta_nh4),
        P_kw = value(b.exprs.P_kw),
        E_kwh = value(b.vars.E_kwh),
        grade1a = grade1a,
    )
end

# ==============================================================================
# 部分 A：海水反渗透（RO）脱盐全耦合求解、水温灵敏度扫描与低能耗运行压力优化
# ==============================================================================
println("\n【部分 A】海水反渗透（RO）脱盐全耦合求解、水温谱扫描与低能耗压力优化")

ro_spec = RoDesalinationSpec(
    "SeawaterRoDesal8040",
    2.5e-3,   # 9.0 m³/h
    35.0,     # 35 g/L 标准海水
    6.2,      # 6.2 MPa 操作压力
    25.0,     # 25.0 °C 设计水温
    220.0,    # 220 m² 有效膜面积
    4.2e-12,  # A_w
    3.0e-8,   # B_s
    3.5e-5,   # k_mt
    0.82,     # 高压泵效率
    0.94,     # PX 等压能量回收效率
)

ro_bundle = build_water_model(ro_spec)
m_ro = ro_bundle.model
rep_ro = check(m_ro)
@assert rep_ro.ok && rep_ro.dof == 0 && rep_ro.kernel_ok
show(stdout, rep_ro)

sol_ro_des = run_task!(m_ro, :ro_steady)
kpi_ro_des = evaluate_kpis(ro_spec, ro_bundle, sol_ro_des)
rt_ro = residuals(m_ro; atol=1e-6)
@assert kpi_ro_des.ok && rt_ro.all_satisfied

@printf("  [25°C / 6.2 MPa 设计] 回收率 = %.2f%% | 脱盐率 = %.2f%% | 极化 β_cp = %.4f\n",
    kpi_ro_des.recovery * 100.0, kpi_ro_des.salt_rejection * 100.0, kpi_ro_des.beta_cp)
@printf("  [25°C / 6.2 MPa 设计] 净比电耗 SEC = %.4f kWh/m³ | 第二定律效率 η_thermo = %.2f%% | 水/盐残差 = %.1e / %.1e\n",
    kpi_ro_des.sec_kwh, kpi_ro_des.eta_thermo * 100.0, kpi_ro_des.water_err, kpi_ro_des.salt_err)

# 1) 零重建水温谱扫描（5 °C 冬季冷水 -> 35 °C 夏季海水，在线 set_value!）
println("\n  [零重建水温灵敏度扫描 @ 6.2 MPa]（ASTM D4516 聚酰胺膜温度效应）：")
println("  水温 (°C) |  TCF_w  | 回收率 (%) | 脱盐率 (%) |  β_cp  | 净比电耗 SEC (kWh/m³) | 第二定律效率 (%)")
println("  " * "-"^88)
ro_5c_kpi = Ref{Any}(nothing)
for T_c in (5.0, 15.0, 25.0, 35.0)
    set_value!(ro_bundle.params.T_op_K, T_c + 273.15)
    s_t = run_task!(m_ro, :ro_steady)
    k_t = evaluate_kpis(ro_spec, ro_bundle, s_t)
    @assert k_t.ok
    T_c == 5.0 && (ro_5c_kpi[] = k_t)
    @printf("    %5.1f   |  %5.3f  |   %6.2f   |   %6.2f   | %6.4f |        %8.4f       |      %6.2f\n",
        T_c, value(ro_bundle.exprs.tcf_w), k_t.recovery * 100.0, k_t.salt_rejection * 100.0,
        k_t.beta_cp, k_t.sec_kwh, k_t.eta_thermo * 100.0)
end
@assert ro_5c_kpi[].recovery < kpi_ro_des.recovery - 0.05 "冬季 5 °C 低温下 RO 回收率应显著下降"
@assert ro_5c_kpi[].sec_kwh > kpi_ro_des.sec_kwh + 0.15 "冬季 5 °C 低温下 RO 比能耗应显著上升"
set_value!(ro_bundle.params.T_op_K, ro_spec.T_op_C + 273.15)
run_task!(m_ro, :ro_steady)

# 2) RO 节能运行压力优化：在满足回收率 >= 42%、结垢上限 <= 50% 与承压 <= 8.3 MPa 下最小化比电耗 SEC
m_ro_opt = Model("RoMinSecOptimization")
@parameters m_ro_opt begin
    Q_f_L_s   = 2.5
    C_f       = 35.0
    P_p_mpa   = 0.101325
    P_0_mpa   = 0.101325
    dP_ch_mpa = 0.15
    T_op_K    = 298.15
    A_m       = 220.0
    A_w_mpa   = 4.2e-6
    k_mt      = 3.5e-5
    vh_mpa    = 2.0 * R_GAS_SI / M_NACL_SI / 1e6
    η_pump    = 0.82
    η_erd     = 0.94
end
@variables m_ro_opt begin
    4.8 <= P_f_opt <= 8.3, start = 6.2     # 决策压力 [MPa]
    0.42 <= rec_opt <= 0.50, start = 0.45  # 回收率（受产能下限 42% 与结垢上限 50% 双约束）
end
@expressions m_ro_opt begin
    Q_p_opt  = Q_f_L_s * rec_opt
    Q_c_opt  = Q_f_L_s * (1.0 - rec_opt)
    J_w_opt  = (Q_p_opt * 1e-3) / A_m
    C_c_opt  = C_f / (1.0 - rec_opt)
    C_m_opt  = exp(J_w_opt / k_mt) * 0.5 * (C_f + C_c_opt)
    π_m_opt  = vh_mpa * T_op_K * C_m_opt
    ndp_opt  = P_f_opt - 0.5 * dP_ch_mpa - P_p_mpa - π_m_opt
    P_net_o  = Q_f_L_s * (P_f_opt - P_0_mpa) / η_pump - η_erd * Q_c_opt * (P_f_opt - dP_ch_mpa - P_0_mpa)
    sec_opt  = P_net_o / (Q_p_opt * 3.6)
end
@equations m_ro_opt J_w_opt / A_w_mpa ~ ndp_opt
@objective m_ro_opt Min sec_opt
sol_ro_opt = solve!(m_ro_opt; disp=false)
@assert sol_ro_opt.ok && 0.419 <= value(rec_opt) <= 0.501 && 4.8 <= value(P_f_opt) <= 8.3
@printf("\n  [RO 低能耗压力优化] 最优压力 P_f = %.3f MPa | 回收率 = %.2f%% (∈ [42%%, 50%%]) | 最低 SEC = %.4f kWh/m³ (耗时 %.2f ms)\n",
    value(P_f_opt), value(rec_opt) * 100.0, sol_ro_opt.objective, sol_ro_opt.elapsed_ms)

# ==============================================================================
# 部分 B：IWA ASM1 好氧曝气池动态仿真 + 三廊道鼓风曝气负荷优化
# ==============================================================================
println("\n【部分 B】污水处理厂 ASM1 好氧曝气池 2 h 动态仿真与三廊道鼓风曝气优化")

asm_spec = AerationBasinSpec("WwtpAerationBasinASM1", 4000.0, 0.20, 0.30, 0.035, 0.0020, 6.5e-7)
asm_bundle = build_water_model(asm_spec)
m_asm = asm_bundle.model

rep_asm = check(m_asm; mode=:simulate, tspan=(0.0, 7200.0), dt=36.0)
@assert rep_asm.ok && rep_asm.dof == 0
sol_asm = run_task!(m_asm, :aeration_2h)
kpi_asm = evaluate_kpis(asm_spec, asm_bundle, sol_asm)
@assert kpi_asm.ok "2 h 好氧曝气池出水未满足 GB 18918 一级 A 达标要求"
@assert length(sol_asm.times) == length(asm_bundle.vars.S_o.trajectory) && length(sol_asm.times) >= 100

@printf("  [2 h 动态仿真] 出水 COD = %.2f mg/L (去除率 %.2f%%) | NH4-N = %.2f mg/L (去除率 %.2f%%)\n",
    kpi_asm.cod_mgL, kpi_asm.eta_cod * 100.0, kpi_asm.nh4_mgL, kpi_asm.eta_nh4 * 100.0)
@printf("  [2 h 动态仿真] 末态 DO = %.2f mg/L | 鼓风功率 = %.2f kW | 2 h 累计电耗 = %.2f kWh (一级 A 达标 = %s)\n",
    kpi_asm.do_mgL, kpi_asm.P_kw, kpi_asm.E_kwh, kpi_asm.grade1a ? "是" : "否")

# 验证 XML 双向回环与 LaTeX/Markdown 展示
xml_asm = to_xml(m_asm)
@assert occursin(ESML_V3_NS, xml_asm) && occursin("aeration_2h", xml_asm)
m_asm_rt = load_xml(xml_asm)
sol_asm_rt = run_task!(m_asm_rt, :aeration_2h)
@assert sol_asm_rt.ok && isapprox(sol_asm_rt["S_o"], value(asm_bundle.vars.S_o); atol=1e-4)
@assert occursin("\\frac{d", sprint(show, MIME"text/latex"(), m_asm))
@assert occursin("Lura.SolveResult", sprint(show, MIME"text/markdown"(), sol_asm))

# 多廊道鼓风机节能负荷分配（LuraAxisArray + LinearAlgebra.dot + @constraints）
lanes = [:lane_A, :lane_B, :lane_C]
c_quad = [1.8e-3, 1.2e-3, 2.2e-3] # 各廊道微孔曝气器阻力二次电耗系数 [kW/(kgO2/h)²]
c_lin  = [0.42, 0.36, 0.48]       # 线性比电耗系数 [kW/(kgO2/h)]（对应 ~2.3 kgO2/kWh 标准充氧效率）
otr_lb = Dict(:lane_A => 40.0, :lane_B => 50.0, :lane_C => 30.0)
otr_ub = Dict(:lane_A => 140.0, :lane_B => 160.0, :lane_C => 120.0)

m_blw = Model("ThreeLaneBlowerDispatch")
@parameters m_blw OTR_req = 260.0   # 常规负荷全厂需氧量 [kgO2/h]（三廊道严格内点最优）
@variables m_blw otr_lb <= Q_o2[lanes] <= otr_ub, start = 90.0
Q_vec = [Q_o2[l] for l in lanes]
@constraints m_blw begin
    oxygen_bal, sum(Q_vec) == OTR_req
end
@objective m_blw Min dot(c_quad, [q^2 for q in Q_vec]) + dot(c_lin, Q_vec)
sol_blw = solve!(m_blw; disp=false)
@assert sol_blw.ok && residuals(m_blw; atol=1e-3).all_satisfied
qv_blw = value(Q_o2)
@assert qv_blw isa LuraAxisArray && isapprox(sum(qv_blw), 260.0; atol=1e-3)
# 等微增率 KKT 校核：三廊道内点最优时边际电耗 2*c_quad[i]*Q[i] + c_lin[i] 严格相等
mc_blw = [2.0 * c_quad[i] * qv_blw[lanes[i]] + c_lin[i] for i in 1:3]
@assert maximum(mc_blw) - minimum(mc_blw) < 1e-2 "三廊道内点优化未满足等微增率 KKT 条件"

# 零重建峰值冲击负荷复算（OTR_req: 260 -> 360 kgO2/h，高效廊道 B 触及 160 kgO2/h 上限）
set_value!(OTR_req, 360.0)
sol_blw_pk = solve!(m_blw; disp=false)
@assert sol_blw_pk.ok
qv_pk = value(Q_o2)
mc_pk = [2.0 * c_quad[i] * qv_pk[lanes[i]] + c_lin[i] for i in 1:3]
@assert isapprox(sum(qv_pk), 360.0; atol=1e-3) && qv_pk[:lane_B] >= 159.5
@assert mc_pk[2] < min(mc_pk[1], mc_pk[3]) "高效廊道 B 触及上限时其边际电耗应低于未饱和廊道"
@printf("  [三廊道曝气优化] 260 kgO2/h => A=%.1f / B=%.1f / C=%.1f (总功 %.2f kW, 等微增 λ=%.3f kW/(kgO2/h))\n",
    qv_blw[:lane_A], qv_blw[:lane_B], qv_blw[:lane_C], sol_blw.objective, mc_blw[1])
@printf("  [冲击负荷 360]   360 kgO2/h => A=%.1f / B=%.1f (上限激活! λ_B=%.3f < λ_A=%.3f) / C=%.1f (总功 %.2f kW)\n",
    qv_pk[:lane_A], qv_pk[:lane_B], mc_pk[2], mc_pk[1], qv_pk[:lane_C], sol_blw_pk.objective)

# ==============================================================================
# 部分 C：Ai4Energy 标准组件库（08-water-treatment）实跑联调与交叉校核
# ==============================================================================
println("\n【部分 C】Ai4Energy 标准组件库（08-water-treatment）实跑联调、交叉校核与双后端路由")

sha_actual = Lura.Library.verify_runtime_sha256()
@assert length(sha_actual) == 64
println("  运行库 SHA-256 校验通过：", sha_actual)

external_water_hits = try
    Lura.Library.search(""; domain="08-water-treatment", tier="community")
catch
    Dict{String,Any}[]
end

if !isempty(external_water_hits)
    println("  已检测到挂载的 Ai4Energy 标准组件库，命中 $(length(external_water_hits)) 个 08-water-treatment 社区组件：")
    for h in external_water_hits
        println("    • ", h["component_id"], " — ", h["display_name"], "（变量数：", h["variables"], "）")
    end

    # 1) 实跑 RoMembraneModule 四工况并与部分 A 原生 Lura.Model 交叉校核
    comp_ro = Lura.Library.load("08-water-treatment/membranes/ro-membrane-desalination:RoMembraneModule")
    @assert check(comp_ro)["ok"] === true
    @assert comp_ro.visual !== nothing && comp_ro.visual["icon_key"] == "ROMembrane"

    r_ro_des  = run(comp_ro; task="ro_design_steady", backend=:auto)
    r_ro_cold = run(comp_ro; task="ro_offdesign_cold_water_5c", backend=:auto)
    r_ro_blk  = run(comp_ro; task="ro_offdesign_low_pressure_blocked", backend=:auto)
    r_ro_ovp  = run(comp_ro; task="ro_offdesign_overpressure_scaling", backend=:auto)
    @assert r_ro_des["ok"] && r_ro_cold["ok"] && r_ro_blk["ok"] && r_ro_ovp["ok"]

    od = r_ro_des["observables"]
    oc = r_ro_cold["observables"]
    ob = r_ro_blk["observables"]
    oo = r_ro_ovp["observables"]

    # 原生 Lura.Model vs 标准库 RoMembraneModule 数值交叉校核（25 °C 设计与 5 °C 冷水）
    drec_25 = abs(kpi_ro_des.recovery - Float64(od["ro.recovery"]))
    dsec_25 = abs(kpi_ro_des.sec_kwh  - Float64(od["ro.sec_net_kwh_m3"]))
    drec_5  = abs(ro_5c_kpi[].recovery - Float64(oc["ro.recovery"]))
    dsec_5  = abs(ro_5c_kpi[].sec_kwh  - Float64(oc["ro.sec_net_kwh_m3"]))
    @assert drec_25 < 1e-4 && dsec_25 < 1e-3 "原生模型与标准库 25°C RO 交叉误差超限"
    @assert drec_5  < 1e-4 && dsec_5  < 1e-3 "原生模型与标准库 5°C RO 交叉误差超限"
    @assert Float64(ob["ro.osmotic_blocked_alarm"]) > 0.99 && Float64(ob["ro.recovery"]) < 1e-6
    @assert Float64(oo["ro.overpressure_alarm"]) > 0.99 && Float64(oo["ro.high_recovery_alarm"]) > 0.99

    @printf("  [标准库联调·RO] 25°C 设计 : rec = %.2f%% (交叉偏差 %.2e), SEC = %.4f kWh/m³ (偏差 %.2e)\n",
        od["ro.recovery"] * 100.0, drec_25, od["ro.sec_net_kwh_m3"], dsec_25)
    @printf("  [标准库联调·RO]  5°C 冷水 : rec = %.2f%% (交叉偏差 %.2e), SEC = %.4f kWh/m³ (偏差 %.2e)\n",
        oc["ro.recovery"] * 100.0, drec_5, oc["ro.sec_net_kwh_m3"], dsec_5)
    @printf("  [标准库联调·RO] 2.2MPa阻断: rec = %.2e, osmotic_blocked_alarm = %.4f\n",
        ob["ro.recovery"], ob["ro.osmotic_blocked_alarm"])
    @printf("  [标准库联调·RO] 8.8MPa超压: rec = %.2f%%, overpressure=%.3f, high_recovery=%.3f\n",
        oo["ro.recovery"] * 100.0, oo["ro.overpressure_alarm"], oo["ro.high_recovery_alarm"])

    # 2) 实跑 ActivatedSludgeAerationBasin 两工况并与部分 B 原生 ASM1 模型交叉校核
    comp_asm = Lura.Library.load("08-water-treatment/plants/aeration-basin-asm-do:ActivatedSludgeAerationBasin")
    @assert check(comp_asm)["ok"] === true
    r_asm_des   = run(comp_asm; task="aeration_2h_sim", backend=:auto)
    r_asm_shock = run(comp_asm; task="aeration_offdesign_high_load_shock", backend=:auto)
    @assert r_asm_des["ok"] && r_asm_shock["ok"]

    oa = r_asm_des["observables"]
    os = r_asm_shock["observables"]
    d_do = abs(kpi_asm.do_mgL - Float64(oa["basin.S_o"]) * 1e3)
    d_ek = abs(kpi_asm.E_kwh  - Float64(oa["basin.E_blower_kwh"]))
    @assert d_do < 0.05 && d_ek < 2.0 "原生模型与标准库 ASM1 曝气池交叉偏差超限"
    @assert Float64(os["basin.low_do_alarm"]) > 0.99 && Float64(os["basin.cod_violation_alarm"]) > 0.99

    @printf("  [标准库联调·ASM1] 2h 设计 : COD = %.2f mg/L, NH4 = %.2f mg/L, DO = %.2f mg/L (交叉偏差 %.3f mg/L), E = %.2f kWh\n",
        oa["basin.S_s"] * 1e3, oa["basin.S_nh"] * 1e3, oa["basin.S_o"] * 1e3, d_do, oa["basin.E_blower_kwh"])
    @printf("  [标准库联调·ASM1] 高负荷冲击: DO = %.2f mg/L, COD = %.2f mg/L, low_do=%.3f, cod_alarm=%.3f\n",
        os["basin.S_o"] * 1e3, os["basin.S_s"] * 1e3, os["basin.low_do_alarm"], os["basin.cod_violation_alarm"])

    @assert occursin("model RoMembraneModule", to_esml(comp_ro))
    @assert occursin(ESML_V3_NS, to_xml(comp_ro))
else
    println("  未检测到外部 ESML_LIBRARY_PATH（可先执行 `Lura.Library.fetch(\"3.0.1\")` 或设置 `ESML_LIBRARY_PATH` 接入全量 08-water-treatment 库）。")
    println("  自动启用零依赖自包含标准库目录，端到端实测 Lura.Library 检索/加载/校验/求解/导出全链路：")
    mktempdir() do tmp_root
        esml_rel = joinpath("08-water-treatment", "membranes", "ro-inline.esml")
        mkpath(joinpath(tmp_root, "08-water-treatment", "membranes"))
        write(joinpath(tmp_root, esml_rel), to_esml(m_ro))
        write(joinpath(tmp_root, "08-water-treatment", "visual-3nf.json"), """
        {
          "schema_version": "2.0",
          "domain": "08-water-treatment",
          "bindings": [
            {
              "component_id": "08-water-treatment/membranes/ro-inline:SeawaterRoDesal8040",
              "display_name": "反渗透（RO）脱盐压力容器（离线自包含演示）",
              "short_desc": "海水 RO 溶解-扩散与浓差极化模型",
              "icon_key": "ROMembrane",
              "params": [{"esml_ref": "P_f_mpa", "label": "高压进水压力"}]
            }
          ]
        }
        """)
        write(joinpath(tmp_root, "catalog.json"), """
        {
          "version": "3.0.1",
          "components": [
            {
              "component_id": "08-water-treatment/membranes/ro-inline:SeawaterRoDesal8040",
              "domain": "08-water-treatment",
              "discipline": "water",
              "tier": "community",
              "model_name": "SeawaterRoDesal8040",
              "esml_path": "08-water-treatment/membranes/ro-inline.esml",
              "variables": 6,
              "decisions": 0,
              "execution_profile": "community_local",
              "param_defaults": {"P_f_mpa": 6.2},
              "tasks": [{"name": "ro_steady", "kind": "steady"}]
            }
          ]
        }
        """)
        hits_tmp = Lura.Library.search("反渗透"; discipline="water", tier="community", root=tmp_root)
        @assert length(hits_tmp) == 1
        comp_tmp = Lura.Library.load(hits_tmp[1]["component_id"]; root=tmp_root)
        @assert check(comp_tmp)["ok"] === true
        res_tmp = run(comp_tmp; task="ro_steady", backend=:auto)
        @assert res_tmp["ok"] === true && res_tmp["backend"] == "local"
        @assert occursin(ESML_V3_NS, to_xml(comp_tmp))
        @printf("    • 自包含目录联调通过：%s | backend=%s | SEC = %.4f kWh/m³\n",
            comp_tmp.component_id, res_tmp["backend"], Float64(res_tmp["observables"]["m.sec_kwh"]))
    end
end

# 3) 演示 .esmlx 加密商业组件护栏（严禁本地解密 [LURA-LIB-003]，支持远端商业求解路由）
mktempdir() do d
    fp = joinpath(d, "water_reuse_plant.esmlx")
    write(fp, UInt8[0x45, 0x53, 0x4d, 0x4c, 0x58, 0x01])
    enc_comp = Lura.Library.load(fp)
    @assert enc_comp.is_encrypted
    caught_enc = Ref(false)
    try
        run(enc_comp; backend=:local)
    catch err
        @assert err isa LibraryError && err.code == "LURA-LIB-003"
        caught_enc[] = true
    end
    @assert caught_enc[]

    mock_enc = (method, url, headers, body) -> begin
        if method == "POST"
            return (202, """{"job_id":"water-enc-01","status":"queued"}""")
        elseif endswith(url, "/result")
            return (200, """{"ok":true,"observables":{"plant.sec_net_kwh_m3":2.42}}""")
        else
            return (200, """{"job_id":"water-enc-01","status":"succeeded"}""")
        end
    end
    res_enc = run(enc_comp; task="design", backend=:auto, host="https://esml-solver.example.invalid", api_key="demo-key", transport=mock_enc)
    @assert res_enc["ok"] === true && res_enc["backend"] == "remote" && isapprox(res_enc["observables"]["plant.sec_net_kwh_m3"], 2.42; atol=1e-9)
    println("  [加密包与远端路由] .esmlx 本地执行精准拦截 [LURA-LIB-003]，:auto 远端商业内核路由求解通过。")
end

println("\n[PASS] 示例 08 全部校验通过（水处理 RO 脱盐/压力优化 + ASM1 曝气/三廊道优化 + 08-water-treatment 标准库与双后端路由）。")
