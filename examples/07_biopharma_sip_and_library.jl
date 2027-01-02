# ==============================================================================
# 示例 07：生物制药在位纯蒸汽灭菌（SIP）与补料分批发酵优化 + 多重分发 + 标准库联调
# ==============================================================================
# 所属行业：生物制药与无菌过程工程（Ai4Energy ESML v3.0.1 · 11-biopharma）
# 维护团队：Ai4Energy · 数智能源研究组（西安交通大学 绿色氢电全国重点实验室 / 新能源科学技术与工程学院）
#
# 场景与核心演示能力：
#   （1）纯正 Julia 多重分发工程建模范式：定义 `AbstractBiopharmaUnit` 抽象设备族，
#       为 `SipVesselSpec`（1000 L 在位纯蒸汽灭菌罐）与 `FedBatchOptSpec`（2000 L 补料分批发酵优化）
#       实现统一泛型接口 `build_unit_model(::AbstractBiopharmaUnit)` 与 `audit_unit`；
#   （2）在位纯蒸汽灭菌（SIP）动态传热与 F0 微生物致死率仿真（参考 PDA TR1 湿热灭菌原理）：
#       - 内置 `props` IAPWS-IF97 真实饱和纯蒸汽压力与汽化潜热（124 °C -> 2.252 bar, 2191 kJ/kg）；
#       - 双热容罐壁/最冷点（冷口袋）动态 ODE + 累计冷凝水 + F0 致死率积分 + `@expressions` 表达式复用；
#       - `@tasks` 挂载 35 min 设计周期与 20 min 缩短验证双任务，`set_value!` 零重建复算冷口袋积液故障工况；
#       - 全轨迹能量守恒闭环校验 + ESML v3.0.1 XML 无损回环 + HTML/LaTeX/Markdown 三模展示；
#   （3）上游补料分批发酵四阶段补料优化：
#       - 使用 `LuraAxisArray` 命名阶段决策变量 `F_stg[[:lag, :exp_1, :exp_2, :prod]]`、
#         `LinearAlgebra.dot` 弱依赖扩展体积/底物约束与 `@constraints` 链式递增约束；
#   （4）Ai4Energy 标准组件库（`11-biopharma`）实跑联调与双后端路由：
#       - 校验社区运行库 `runtime_filename()` 与 SHA-256（`Lura.Library.verify_runtime_sha256()`）；
#       - 自动识别 `ESML_LIBRARY_PATH` / 本地缓存中的 `11-biopharma` 标准库并实跑
#         `SipSterilizationVessel` 与 `FedBatchFermenter` 全工况（含原生模型 vs 标准库交叉校核）；
#       - 离线无外部标准库时自动构建临时自包含目录验证完整 `Lura.Library` 检索/加载/运行/导出/远端路由链路。
#
# 运行方式：
#   # 独立离线运行（零外部路径依赖）
#   julia --project=. examples/07_biopharma_sip_and_library.jl
#
#   # 接入 Ai4Energy 标准组件库全量联调（需先执行 Lura.Library.fetch("3.0.1") 或设置 ESML_LIBRARY_PATH）
#   ESML_LIBRARY_PATH=/path/to/esml-libraries julia --project=. examples/07_biopharma_sip_and_library.jl
# ==============================================================================

using Lura
using LinearAlgebra
using Printf

println("="^80)
println("示例 07 · 生物制药在位纯蒸汽灭菌（SIP）与补料分批发酵 + 多重分发 + 11-biopharma 联调")
println("内置 ESML 引擎：", engine_version(), " | C-ABI ", abi_version(), " | 运行库：", runtime_filename())
println("="^80)

const ESML_V3_NS = "xmlns=\"https://www.ai4energy.cn/esml/v3\""
const LN10_VAL   = log(10.0)

# ==============================================================================
# 1. 多重分发设备抽象层（AbstractBiopharmaUnit）
# ==============================================================================
abstract type AbstractBiopharmaUnit end

struct SipVesselSpec <: AbstractBiopharmaUnit
    name::String
    T_steam::Float64     # 饱和纯蒸汽温度 [K]（设计 397.15 K = 124.0 °C）
    T_amb::Float64       # 洁净室环境温度 [K]
    T_init::Float64      # 罐体初始温度 [K]
    P_mawp::Float64      # 容器最高允许工作压力 MAWP [Pa]（3.50 bar）
    C_wall::Float64      # 316L 罐壁热容 [J/K]
    C_cold::Float64      # 最冷点（排液阀/冷口袋）热容 [J/K]
    UA_steam::Float64    # 蒸汽冷凝传热导纳 [W/K]
    UA_cold::Float64     # 罐壁至最冷点导热导纳 [W/K]
    UA_amb::Float64      # 罐壁对外环境散热导纳 [W/K]
    F0_req_min::Float64  # 湿热灭菌等效时间达标线 [min]（通常 >= 15 min）
end

struct FedBatchOptSpec <: AbstractBiopharmaUnit
    name::String
    stages::Vector{Symbol}
    dt_h::Vector{Float64}      # 各阶段时长 [h]
    F_min_L_h::Vector{Float64} # 各阶段补料下限 [L/h]
    F_max_L_h::Vector{Float64} # 各阶段补料上限 [L/h]
    F_ref_L_h::Vector{Float64} # 各阶段代谢匹配参考补料率 [L/h]
    w_track::Vector{Float64}   # 代谢跟踪二次惩罚权重 [-]
    V_init_L::Float64          # 初始装液量 [L]
    V_max_L::Float64           # 最大安全工作装液量 [L]
    S_feed_gL::Float64         # 无菌葡萄糖补料浓度 [g/L]
    M_gluc_min_kg::Float64     # 批次最低总补糖量 [kg]
end

# 统一泛型构建接口：通过多重分发为不同生物制药单元生成原生 Lura.Model
function build_unit_model(spec::SipVesselSpec; backend::AbstractBackend=LocalBackend())
    # 直接通过 Lura.props 多重分发调用内置 IAPWS-IF97 饱和蒸汽物性
    P_stm = props("psat", "water"; T=spec.T_steam, x=1.0)
    h_vap = props("h", "water"; T=spec.T_steam, x=1.0)
    h_liq = props("h", "water"; T=spec.T_steam, x=0.0)
    h_fg  = h_vap - h_liq

    m = Model(spec.name; backend=backend)

    @parameters m begin
        T_steam      = spec.T_steam,                 unit = "K"
        T_amb        = spec.T_amb,                   unit = "K"
        tau_sw       = spec.C_wall / spec.UA_steam,  unit = "s"       # 蒸汽冷凝加热壁面时间常数 [s]
        tau_wc       = spec.C_wall / spec.UA_cold,   unit = "s"       # 罐壁向冷点导热时间常数 [s]
        tau_wa       = spec.C_wall / spec.UA_amb,    unit = "s"       # 罐壁对环境散热时间常数 [s]
        tau_cold     = spec.C_cold / spec.UA_cold,   unit = "s"       # 最冷点热弛豫时间常数 [s]
        dT_unit      = 1.0,                          unit = "deltaK"  # 单位温差基准 [deltaK]
        m_cond_per_K = spec.UA_steam / h_fg,         unit = "kg/s"    # 单位壁面过冷度冷凝蒸汽流量 [kg/s]
        T_ref        = 394.25,                       unit = "K"       # 121.1 °C 湿热灭菌基准温度
        z_val        = 10.0,                         unit = "deltaK"  # 嗜热脂肪地芽孢杆菌 z 值
    end

    @variables m begin
        T_wall = spec.T_init, unit = "K"
        T_cold = spec.T_init, unit = "K"
        M_cond = 0.0,         unit = "kg"
        F0_s   = 0.0,         unit = "s"
    end

    # @expressions 声明可复用物理表达式（全方程严格通过 ESML SI 量纲检查，零额外求解变量）
    @expressions m begin
        m_steam     = m_cond_per_K * ((T_steam - T_wall) / dT_unit)
        lethal_rate = exp(LN10_VAL * ((T_cold - T_ref) / z_val))
    end

    @equations m begin
        D(T_wall) ~ (T_steam - T_wall) / tau_sw - (T_wall - T_cold) / tau_wc - (T_wall - T_amb) / tau_wa
        D(T_cold) ~ (T_wall - T_cold) / tau_cold
        D(M_cond) ~ m_steam
        D(F0_s)   ~ lethal_rate
    end

    # 显式注册 35 min 设计周期与 20 min 缩短验证周期双任务
    @tasks m begin
        sip_35min : simulate, tspan = (0.0, 2100.0), dt = 10.5
        sip_20min : simulate, tspan = (0.0, 1200.0), dt = 10.0
    end

    return (
        model = m,
        P_steam = P_stm,
        h_fg = h_fg,
        params = (T_steam=T_steam, tau_wc=tau_wc, tau_cold=tau_cold, m_cond_per_K=m_cond_per_K),
        vars = (T_wall=T_wall, T_cold=T_cold, M_cond=M_cond, F0_s=F0_s),
        exprs = (m_steam=m_steam, lethal_rate=lethal_rate),
    )
end

function build_unit_model(spec::FedBatchOptSpec; backend::AbstractBackend=LocalBackend())
    m = Model(spec.name; backend=backend)
    n = length(spec.stages)
    lb_map   = Dict(spec.stages[i] => spec.F_min_L_h[i] for i in 1:n)
    ub_map   = Dict(spec.stages[i] => spec.F_max_L_h[i] for i in 1:n)
    init_map = Dict(spec.stages[i] => clamp(spec.F_ref_L_h[i], spec.F_min_L_h[i], spec.F_max_L_h[i]) for i in 1:n)

    # LuraAxisArray 命名轴决策变量：按生物工艺阶段符号直接索引
    @variables m begin
        lb_map <= F_stg[spec.stages] <= ub_map, start = init_map
    end

    # 借助 LuraLinearAlgebraExt 弱依赖扩展直接使用 LinearAlgebra.dot 构建体积与补糖衡算表达式
    F_vec = [F_stg[s] for s in spec.stages]
    @expressions m begin
        V_added_L = dot(spec.dt_h, F_vec)
        V_final_L = spec.V_init_L + V_added_L
        M_gluc_kg = V_added_L * (spec.S_feed_gL / 1000.0)
    end

    @constraints m begin
        vol_cap,  V_final_L <= spec.V_max_L
        gluc_req, M_gluc_kg >= spec.M_gluc_min_kg
        ramp_up,  F_stg[:lag] <= F_stg[:exp_1] <= F_stg[:exp_2]
    end

    # 最小化偏离细胞代谢需糖曲线的加权二次偏差（同时抑制过度补料造成的溢流与溶氧受限）
    @objective m Min sum(spec.w_track[i] * (F_stg[spec.stages[i]] - spec.F_ref_L_h[i])^2 for i in 1:n)

    add_task!(m, OptimizeTask("opt_feed_profile"))
    return (
        model = m,
        F_stg = F_stg,
        exprs = (V_added_L=V_added_L, V_final_L=V_final_L, M_gluc_kg=M_gluc_kg),
    )
end

# 统一泛型合规审计函数：对不同设备类型分派不同的工程判据
function audit_unit(spec::SipVesselSpec, bundle, sol::SolveResult)
    T_cold_end = value(bundle.vars.T_cold)
    F0_min     = value(bundle.vars.F0_s) / 60.0
    slr_log10  = value(bundle.vars.F0_s) / 90.0
    P_stm_now  = props("psat", "water"; T=bundle.params.T_steam.val, x=1.0)
    sterile_ok = F0_min >= spec.F0_req_min
    mawp_ok    = P_stm_now <= spec.P_mawp
    return (
        ok = sol.ok && sterile_ok && mawp_ok,
        T_cold_K = T_cold_end,
        T_cold_C = T_cold_end - 273.15,
        F0_min = F0_min,
        slr_log10 = slr_log10,
        P_steam_bar = P_stm_now / 1e5,
        sterile_ok = sterile_ok,
        mawp_ok = mawp_ok,
    )
end

function audit_unit(spec::FedBatchOptSpec, bundle, sol::SolveResult)
    V_end   = value(bundle.exprs.V_final_L)
    M_gluc  = value(bundle.exprs.M_gluc_kg)
    F_vals  = value(bundle.F_stg)   # 保持 LuraAxisArray 命名轴返回
    vol_ok  = V_end <= spec.V_max_L + 1e-3
    gluc_ok = M_gluc >= spec.M_gluc_min_kg - 1e-3
    ramp_ok = F_vals[:lag] <= F_vals[:exp_1] + 1e-3 && F_vals[:exp_1] <= F_vals[:exp_2] + 1e-3
    return (
        ok = sol.ok && vol_ok && gluc_ok && ramp_ok,
        V_final_L = V_end,
        M_gluc_kg = M_gluc,
        F_vals = F_vals,
        vol_ok = vol_ok,
        gluc_ok = gluc_ok,
        ramp_ok = ramp_ok,
    )
end

# ==============================================================================
# 部分 A：在位纯蒸汽灭菌罐（SIP）动态仿真、能量闭环、故障复算与 XML 回环
# ==============================================================================
println("\n【部分 A】生物制药 1000 L 反应罐在位纯蒸汽灭菌（SIP）动态仿真与多任务调度")

sip_spec = SipVesselSpec(
    "BioSipVessel1000L",
    397.15,   # 124.0 °C 饱和纯蒸汽
    295.15,   # 22.0 °C 洁净室环境
    298.15,   # 25.0 °C 初始罐温
    3.50e5,   # 3.50 bar MAWP 最高允许工作压力
    3.25e5,   # C_wall = 325 kJ/K
    4.50e4,   # C_cold = 45 kJ/K
    1800.0,   # UA_steam = 1800 W/K
    220.0,    # UA_cold = 220 W/K
    18.0,     # UA_amb = 18 W/K
    15.0,     # F0 >= 15.0 min 达标线
)

sip_bundle = build_unit_model(sip_spec)
m_sip = sip_bundle.model

# 求解前静态与物理域预检
rep_sip = check(m_sip; mode=:simulate, tspan=(0.0, 2100.0), dt=10.5)
@assert rep_sip.ok && rep_sip.dof == 0 && rep_sip.kernel_ok "SIP 动态模型静态预检未通过"
show(stdout, rep_sip)

# 1) 执行 35 min 设计灭菌任务（Symbol 任务名多重分发）
sol_sip_35 = run_task!(m_sip, :sip_35min)
aud_sip_35 = audit_unit(sip_spec, sip_bundle, sol_sip_35)
@assert aud_sip_35.ok "35 min GMP 设计灭菌周期未达标"

# 理论稳态渐近温度校核：T_eq = (UA_steam*T_steam + UA_amb*T_amb) / (UA_steam + UA_amb)
T_eq_asymp = (sip_spec.UA_steam * sip_spec.T_steam + sip_spec.UA_amb * sip_spec.T_amb) /
             (sip_spec.UA_steam + sip_spec.UA_amb)
@assert abs(aud_sip_35.T_cold_K - T_eq_asymp) < 0.25 "35 min 末最冷点温度应接近稳态热平衡渐近值"
@assert 20.0 < aud_sip_35.F0_min < 28.0

# 2) 全轨迹能量守恒闭环校验：M_cond * h_fg ≈ 罐体储热增量 + 累计环境散热
t_sip = sol_sip_35.times
Tw_traj = sip_bundle.vars.T_wall.trajectory
Tc_traj = sip_bundle.vars.T_cold.trajectory
@assert length(t_sip) == length(Tw_traj) == length(Tc_traj) && length(t_sip) >= 100

E_loss_J = let acc = 0.0
    for i in 1:(length(t_sip) - 1)
        dt_i = t_sip[i + 1] - t_sip[i]
        q1 = sip_spec.UA_amb * (Tw_traj[i]     - sip_spec.T_amb)
        q2 = sip_spec.UA_amb * (Tw_traj[i + 1] - sip_spec.T_amb)
        acc += 0.5 * (q1 + q2) * dt_i
    end
    acc
end
E_stored_J = sip_spec.C_wall * (value(sip_bundle.vars.T_wall) - sip_spec.T_init) +
             sip_spec.C_cold * (value(sip_bundle.vars.T_cold) - sip_spec.T_init)
E_steam_J  = value(sip_bundle.vars.M_cond) * sip_bundle.h_fg
sip_ebal_rel = abs(E_steam_J - (E_stored_J + E_loss_J)) / E_steam_J
@assert sip_ebal_rel < 5e-3 "SIP 35 min 能量守恒闭环相对误差超限：$(sip_ebal_rel)"

# 同时验证 @expressions 中间表达式的 value(::AbstractLuraNode) 多重分发读取
m_stm_end = value(sip_bundle.exprs.m_steam)
lr_end    = value(sip_bundle.exprs.lethal_rate)
@assert isfinite(m_stm_end) && m_stm_end > 0.0 && isfinite(lr_end) && lr_end > 1.0

@printf("  [35 min 设计周期] 饱和纯蒸汽 P = %.3f bar (< 3.50 bar MAWP), h_fg = %.1f kJ/kg\n",
    aud_sip_35.P_steam_bar, sip_bundle.h_fg / 1e3)
@printf("  [35 min 设计周期] 罐壁 T_wall = %.2f °C | 最冷点 T_cold = %.2f °C [渐近 %.2f °C]\n",
    value(sip_bundle.vars.T_wall) - 273.15, aud_sip_35.T_cold_C, T_eq_asymp - 273.15)
@printf("  [35 min 设计周期] 累计冷凝水 M_cond = %.2f kg | F0 = %.2f min (SLR = %.2f log10) | 能量闭环误差 %.4f%%\n",
    value(sip_bundle.vars.M_cond), aud_sip_35.F0_min, aud_sip_35.slr_log10, sip_ebal_rel * 100.0)

# 3) 执行 20 min 缩短验证周期（多任务按名切换）
sol_sip_20 = run_task!(m_sip, :sip_20min)
aud_sip_20 = audit_unit(sip_spec, sip_bundle, sol_sip_20)
@assert sol_sip_20.ok && aud_sip_20.F0_min < aud_sip_35.F0_min
@printf("  [20 min 短周期]   最冷点 T_cold = %.2f °C | F0 = %.2f min（达标状态 = %s）\n",
    aud_sip_20.T_cold_C, aud_sip_20.F0_min, aud_sip_20.sterile_ok ? "通过" : "未达标")

# 4) 零重建在线故障推演（set_value! 模拟冷口袋积液 UA_cold: 220 -> 45 W/K + 欠温蒸汽 115 °C）
T_stm_cold   = 388.15
UA_cold_fail = 45.0
h_fg_cold    = props("h", "water"; T=T_stm_cold, x=1.0) - props("h", "water"; T=T_stm_cold, x=0.0)
set_value!(sip_bundle.params.T_steam,      T_stm_cold)
set_value!(sip_bundle.params.tau_wc,       sip_spec.C_wall / UA_cold_fail)
set_value!(sip_bundle.params.tau_cold,     sip_spec.C_cold / UA_cold_fail)
set_value!(sip_bundle.params.m_cond_per_K, sip_spec.UA_steam / h_fg_cold)
sol_sip_fail = run_task!(m_sip, :sip_35min)
aud_sip_fail = audit_unit(sip_spec, sip_bundle, sol_sip_fail)
@assert sol_sip_fail.ok && !aud_sip_fail.sterile_ok && aud_sip_fail.F0_min < 1.0 "欠温+冷口袋积液故障必须检出 F0 灭菌失败"
@printf("  [故障推演: 冷口袋积液+115°C] T_cold = %.2f °C | F0 = %.3f min (< 15 min) => 成功捕获灭菌失败风险！\n",
    aud_sip_fail.T_cold_C, aud_sip_fail.F0_min)

# 恢复设计参数并验证 XML 双向无损回环 + 三模富展示
set_value!(sip_bundle.params.T_steam,      sip_spec.T_steam)
set_value!(sip_bundle.params.tau_wc,       sip_spec.C_wall / sip_spec.UA_cold)
set_value!(sip_bundle.params.tau_cold,     sip_spec.C_cold / sip_spec.UA_cold)
set_value!(sip_bundle.params.m_cond_per_K, sip_spec.UA_steam / sip_bundle.h_fg)
sol_sip_restore = run_task!(m_sip, :sip_35min)
@assert isapprox(value(sip_bundle.vars.F0_s) / 60.0, aud_sip_35.F0_min; atol=1e-6)

xml_sip = to_xml(m_sip)
@assert occursin(ESML_V3_NS, xml_sip) && occursin("sip_35min", xml_sip) && occursin("sip_20min", xml_sip)
m_sip_rt = load_xml(xml_sip)
sol_sip_rt = run_task!(m_sip_rt, :sip_35min)
@assert sol_sip_rt.ok && isapprox(sol_sip_rt["T_cold"], aud_sip_35.T_cold_K; atol=1e-2)
@assert isapprox(sol_sip_rt["F0_s"] / 60.0, aud_sip_35.F0_min; atol=5e-2)

html_sip = sprint(show, MIME"text/html"(), m_sip)
ltx_sip  = sprint(show, MIME"text/latex"(), m_sip)
md_sip   = sprint(show, MIME"text/markdown"(), sol_sip_restore)
@assert occursin("Lura.Model", html_sip) && occursin("\\frac{dT", ltx_sip) && occursin("Lura.SolveResult", md_sip)
println("  [XML 回环与三模渲染] 双向回环 T_cold/F0 误差 < 0.05，HTML($(length(html_sip)) B) / LaTeX($(length(ltx_sip)) B) / Markdown($(length(md_sip)) B) 校验通过。")

# ==============================================================================
# 部分 B：上游 2000 L 补料分批发酵四阶段补料优化（LuraAxisArray + LinearAlgebra.dot）
# ==============================================================================
println("\n【部分 B】上游 2000 L 补料分批发酵四阶段补料曲线优化（LuraAxisArray + dot + @constraints）")

fb_spec = FedBatchOptSpec(
    "FedBatchFeedOpt2000L",
    [:lag, :exp_1, :exp_2, :prod],
    [2.0, 3.0, 3.0, 4.0],         # 总补料时段 12 h
    [2.0, 6.0, 10.0, 8.0],        # 下限 [L/h]
    [12.0, 22.0, 30.0, 26.0],     # 上限 [L/h]
    [5.0, 14.0, 24.0, 19.0],      # 理想代谢需糖参考曲线 [L/h]（无约束总补料 200 L，超溢罐阈值）
    [1.0, 1.4, 2.0, 1.2],         # 阶段偏离惩罚权重
    2430.0,                       # 初始装液量 2430 L（仅剩 170 L 装液裕度至 V_max=2600 L！）
    2600.0,                       # 最大安全工作装液量 2600 L (2.60 m³)
    200.0,                        # 无菌葡萄糖补料浓度 200 g/L
    30.0,                         # 批次最低总补糖量 30.0 kg（对应 >= 150 L 补料）
)

fb_bundle = build_unit_model(fb_spec)
m_fb_opt  = fb_bundle.model
rep_fb    = check(m_fb_opt)
@assert rep_fb.ok && rep_fb.mode == :optimize

sol_fb_opt = run_task!(m_fb_opt, :opt_feed_profile)
aud_fb_opt = audit_unit(fb_spec, fb_bundle, sol_fb_opt)
@assert aud_fb_opt.ok "补料分批发酵补料曲线优化未满足体积/补糖/递增约束"
rt_fb = residuals(m_fb_opt; atol=1e-3)
@assert rt_fb.all_satisfied

# 理论 KKT 检验：理想需糖曲线总加液 200 L > 剩余裕度 170 L，因此装液上限 vol_cap 必严格激活（V_final ≈ 2600 L）
@assert isapprox(aud_fb_opt.V_final_L, fb_spec.V_max_L; atol=0.2) "装液上限约束 V_final <= 2600 L 应处于激活态"
# 对比均分安全基准（170 L / 12 h = 14.167 L/h 等速补料）的代谢跟踪误差
F_flat = fill(170.0 / 12.0, 4)
obj_flat = sum(fb_spec.w_track[i] * (F_flat[i] - fb_spec.F_ref_L_h[i])^2 for i in 1:4)
@assert sol_fb_opt.objective < obj_flat

println("  阶段   | 时长 (h) | 参考需糖 (L/h) | 最优补料 (L/h) | 区间 [min, max] (L/h)")
println("  " * "-"^72)
for (i, st) in enumerate(fb_spec.stages)
    @printf("  %-6s |   %4.1f   |     %6.2f     |     %6.2f     | [%4.1f, %4.1f]\n",
        String(st), fb_spec.dt_h[i], fb_spec.F_ref_L_h[i], aud_fb_opt.F_vals[st],
        fb_spec.F_min_L_h[i], fb_spec.F_max_L_h[i])
end
@printf("  终态装液量 = %.2f L (上限 %.1f L，精确激活) | 总补糖量 = %.2f kg (>= %.1f kg)\n",
    aud_fb_opt.V_final_L, fb_spec.V_max_L, aud_fb_opt.M_gluc_kg, fb_spec.M_gluc_min_kg)
@printf("  代谢跟踪目标值：等速安全基准 %.2f -> Lura 优化 %.4f（降低 %.1f%%，耗时 %.2f ms）\n",
    obj_flat, sol_fb_opt.objective, (1.0 - sol_fb_opt.objective / obj_flat) * 100.0, sol_fb_opt.elapsed_ms)

# ==============================================================================
# 部分 C：Ai4Energy 标准组件库（11-biopharma）实跑联调、SHA-256 校验与双后端路由
# ==============================================================================
println("\n【部分 C】Ai4Energy 标准组件库（11-biopharma）实跑联调、SHA-256 校验与双后端路由")

# 1) 本地运行库 SHA-256 完整性校验 + 篡改拦截验证 [LURA-LIB-004]
sha_actual = Lura.Library.verify_runtime_sha256()
@assert length(sha_actual) == 64
println("  运行库 SHA-256 校验通过：", sha_actual)

caught_sha = Ref(false)
try
    Lura.Library.verify_runtime_sha256(; expected_sha256=repeat("0", 64))
catch err
    @assert err isa LibraryError && err.code == "LURA-LIB-004"
    caught_sha[] = true
end
@assert caught_sha[] "伪造 SHA-256 必须抛出 [LURA-LIB-004]"

# 2) 检测是否已挂载外部标准组件库（支持 ESML_LIBRARY_PATH 或默认缓存 ~/.cache/esml/libraries/3.0.1，零硬编码路径）
external_biopharma_hits = try
    Lura.Library.search(""; domain="11-biopharma", tier="community")
catch
    Dict{String,Any}[]
end

if !isempty(external_biopharma_hits)
    println("  已检测到本地/环境变量挂载的 Ai4Energy 标准组件库，命中 $(length(external_biopharma_hits)) 个 11-biopharma 社区组件：")
    for h in external_biopharma_hits
        println("    • ", h["component_id"], " — ", h["display_name"], "（变量数：", h["variables"], "）")
    end

    # 2a) 加载并实跑 11-biopharma/sterilization/sip-thermal-sterilization:SipSterilizationVessel
    comp_sip = Lura.Library.load("11-biopharma/sterilization/sip-thermal-sterilization:SipSterilizationVessel")
    @assert check(comp_sip)["ok"] === true
    @assert comp_sip.visual !== nothing && haskey(comp_sip.visual, "icon_key")

    r_sip_des  = run(comp_sip; task="sip_cycle_35min", backend=:auto)
    r_sip_cold = run(comp_sip; task="sip_offdesign_cold_pocket_fail", backend=:auto)
    r_sip_over = run(comp_sip; task="sip_offdesign_overpressure", backend=:auto)
    @assert r_sip_des["ok"] && r_sip_des["backend"] == "local"
    @assert r_sip_cold["ok"] && r_sip_over["ok"]

    o_des  = r_sip_des["observables"]
    o_cold = r_sip_cold["observables"]
    o_over = r_sip_over["observables"]

    # 原生 Lura.Model SIP 仿真 vs 标准库 SipSterilizationVessel 数值交叉校核
    dT_cross = abs(aud_sip_35.T_cold_K - Float64(o_des["vessel.T_cold"]))
    dF_cross = abs(aud_sip_35.F0_min   - Float64(o_des["vessel.F0_min"]))
    @assert dT_cross < 0.05 "原生 Lura.Model 与标准库 SIP 最冷点温度偏差过大：$(dT_cross) K"
    @assert dF_cross < 0.5  "原生 Lura.Model 与标准库 SIP F0 偏差过大：$(dF_cross) min"
    @assert Float64(o_des["vessel.sterility_fail_alarm"]) < 1e-6
    @assert Float64(o_cold["vessel.sterility_fail_alarm"]) > 0.99
    @assert Float64(o_over["vessel.overpressure_alarm"]) > 0.99 && Float64(o_over["vessel.domain_violation_alarm"]) > 0.99

    @printf("  [标准库联调·SIP] 设计 35 min : T_cold = %.2f K (交叉偏差 %.4f K), F0 = %.2f min (交叉偏差 %.3f min), 告警全灭\n",
        o_des["vessel.T_cold"], dT_cross, o_des["vessel.F0_min"], dF_cross)
    @printf("  [标准库联调·SIP] 冷口袋故障  : T_cold = %.2f K, F0 = %.3f min, sterility_fail_alarm = %.3f\n",
        o_cold["vessel.T_cold"], o_cold["vessel.F0_min"], o_cold["vessel.sterility_fail_alarm"])
    @printf("  [标准库联调·SIP] 142°C 超压  : P_steam = %.3f bar, overpressure_alarm = %.3f, domain_alarm = %.3f\n",
        o_over["vessel.P_steam"] / 1e5, o_over["vessel.overpressure_alarm"], o_over["vessel.domain_violation_alarm"])

    # 2b) 加载并实跑 11-biopharma/upstream/fedbatch-fermenter:FedBatchFermenter
    comp_fb = Lura.Library.load("11-biopharma/upstream/fedbatch-fermenter:FedBatchFermenter")
    @assert check(comp_fb)["ok"] === true

    r_fb_des  = run(comp_fb; task="fedbatch_design_8h", backend=:auto)
    r_fb_st   = run(comp_fb; task="fedbatch_offdesign_feed_stop_24h", backend=:auto)
    r_fb_ovf  = run(comp_fb; task="fedbatch_offdesign_overfeed_cooling_loss", backend=:auto)
    @assert r_fb_des["ok"] && r_fb_st["ok"] && r_fb_ovf["ok"]

    ofb_d = r_fb_des["observables"]
    ofb_s = r_fb_st["observables"]
    ofb_o = r_fb_ovf["observables"]
    @assert Float64(ofb_d["fermenter.starvation_alarm"]) < 1e-6 && Float64(ofb_d["fermenter.temp_alarm"]) < 1e-6
    @assert Float64(ofb_s["fermenter.starvation_alarm"]) > 0.99
    @assert Float64(ofb_o["fermenter.overfill_alarm"]) > 0.99 && Float64(ofb_o["fermenter.temp_alarm"]) > 0.99 && Float64(ofb_o["fermenter.do_alarm"]) > 0.99

    @printf("  [标准库联调·发酵] 8 h 设计工况 : V = %.3f m³, X = %.2f g/L, P = %.2f g/L, T = %.2f °C, DO = %.1f%%\n",
        ofb_d["fermenter.V"], ofb_d["fermenter.X"], ofb_d["fermenter.P"], ofb_d["fermenter.T"] - 273.15, ofb_d["fermenter.do_pct"])
    @printf("  [标准库联调·发酵] 断料 24 h   : S = %.2e g/L, starvation_alarm = %.3f\n",
        ofb_s["fermenter.S"], ofb_s["fermenter.starvation_alarm"])
    @printf("  [标准库联调·发酵] 过补失冷    : V = %.2f m³, T = %.2f °C, DO = %.1f%%, 溢罐/超温/低DO三重告警全触发\n",
        ofb_o["fermenter.V"], ofb_o["fermenter.T"] - 273.15, ofb_o["fermenter.do_pct"])

    # 校验标准库组件多重分发导出与商业加密包护栏
    @assert occursin("model SipSterilizationVessel", to_esml(comp_sip))
    @assert occursin(ESML_V3_NS, to_xml(comp_sip))
    caught_esmlx = Ref(false)
    try
        to_esmlx(comp_sip)
    catch err
        @assert err isa LibraryError && err.code == "LURA-LIB-003"
        caught_esmlx[] = true
    end
    @assert caught_esmlx[]
else
    println("  未检测到外部 ESML_LIBRARY_PATH（可先执行 `Lura.Library.fetch(\"3.0.1\")` 或设置 `ESML_LIBRARY_PATH` 接入全量 11-biopharma 库）。")
    println("  自动启用零依赖自包含标准库目录，端到端实测 Lura.Library 检索/加载/校验/求解/导出全链路：")
    mktempdir() do tmp_root
        esml_rel = joinpath("11-biopharma", "sterilization", "sip-inline.esml")
        mkpath(joinpath(tmp_root, "11-biopharma", "sterilization"))
        write(joinpath(tmp_root, esml_rel), to_esml(m_sip))
        write(joinpath(tmp_root, "11-biopharma", "visual-3nf.json"), """
        {
          "schema_version": "2.0",
          "domain": "11-biopharma",
          "bindings": [
            {
              "component_id": "11-biopharma/sterilization/sip-inline:BioSipVessel1000L",
              "display_name": "在位纯蒸汽灭菌罐（离线自包含演示）",
              "short_desc": "1000 L SIP 湿热灭菌双热容与 F0 致死率模型",
              "icon_key": "StorageTank",
              "params": [{"esml_ref": "T_steam", "label": "纯蒸汽温度"}]
            }
          ]
        }
        """)
        write(joinpath(tmp_root, "catalog.json"), """
        {
          "version": "3.0.1",
          "components": [
            {
              "component_id": "11-biopharma/sterilization/sip-inline:BioSipVessel1000L",
              "domain": "11-biopharma",
              "discipline": "biopharma",
              "tier": "community",
              "model_name": "BioSipVessel1000L",
              "esml_path": "11-biopharma/sterilization/sip-inline.esml",
              "variables": 4,
              "decisions": 0,
              "execution_profile": "community_local",
              "param_defaults": {"T_steam": 397.15},
              "tasks": [{"name": "sip_35min", "kind": "simulate"}]
            }
          ]
        }
        """)
        hits_tmp = Lura.Library.search("灭菌"; discipline="biopharma", tier="community", root=tmp_root)
        @assert length(hits_tmp) == 1
        comp_tmp = Lura.Library.load(hits_tmp[1]["component_id"]; root=tmp_root)
        @assert check(comp_tmp)["ok"] === true
        res_tmp = run(comp_tmp; task="sip_35min", backend=:auto)
        @assert res_tmp["ok"] === true && res_tmp["backend"] == "local"
        @assert occursin(ESML_V3_NS, to_xml(comp_tmp))
        @printf("    • 自包含目录联调通过：%s | backend=%s | F0 = %.2f min\n",
            comp_tmp.component_id, res_tmp["backend"], Float64(res_tmp["observables"]["m.F0_s [s]"]) / 60.0)
    end
end

# 3) 演示内存文档组件 from_document + 超规模模型双后端自动路由（本地拦截 LURA-LIB-002 -> 远端 /v1/jobs 自动接管）
inline_comp = Lura.Library.from_document(to_esml(m_sip); component_id="11-biopharma/inline:SipInline", domain="11-biopharma", discipline="biopharma", model_name="BioSipVessel1000L")
res_inline = run(inline_comp; task="sip_35min", backend=:local)
@assert res_inline["ok"] === true && res_inline["backend"] == "local"

big_lines = String["esml BiopharmaPlant300 version \"3.0.1\"", "", "model BiopharmaPlant300 {"]
for i in 1:280
    push!(big_lines, "  var c$(i) : Real init 1.0")
end
for i in 1:280
    push!(big_lines, "  eq eq$(i) : c$(i) = $(Float64(i))")
end
append!(big_lines, ["}", "", "system S {", "  inst p : BiopharmaPlant300", "}", "", "task plant_steady : steady (system=S) {", "  obs p.c1", "}"])
big_bio_comp = Lura.Library.from_document(join(big_lines, "\n") * "\n"; component_id="11-biopharma/plant:BiopharmaPlant300", domain="11-biopharma", discipline="biopharma", model_name="BiopharmaPlant300")

caught_scale = Ref(false)
try
    run(big_bio_comp; task="plant_steady", backend=:local)
catch err
    @assert err isa LibraryError && err.code == "LURA-LIB-002"
    caught_scale[] = true
end
@assert caught_scale[] "超 256 变量组件在 :local 模式必须触发 [LURA-LIB-002]"

mock_remote = (method, url, headers, body) -> begin
    if method == "POST"
        return (202, """{"job_id":"bio-300","status":"queued"}""")
    elseif endswith(url, "/result")
        return (200, """{"ok":true,"observables":{"p.c1":1.0}}""")
    else
        return (200, """{"job_id":"bio-300","status":"succeeded"}""")
    end
end
res_auto_remote = run(big_bio_comp; task="plant_steady", backend=:auto, host="https://esml-solver.example.invalid", api_key="demo-key", transport=mock_remote)
@assert res_auto_remote["ok"] === true && res_auto_remote["backend"] == "remote" && res_auto_remote["observables"]["p.c1"] == 1.0
println("  [双后端自动路由] 280 变量全厂模型：:local 精准拦截 [LURA-LIB-002]，:auto 自动切至远端 /v1/jobs 求解成功。")

println("\n[PASS] 示例 07 全部校验通过（生物制药 SIP/发酵优化 + 多重分发设备抽象 + 11-biopharma 标准库与双后端路由）。")
