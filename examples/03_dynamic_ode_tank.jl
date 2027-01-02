# ==============================================================================
# 示例 03：动态 ODE 仿真 —— 蓄热水箱热惯性降温、全轨迹采样与能量守恒闭环
# ==============================================================================
# 场景说明：
#   工业集中供热蓄热水箱（总水容积 V = 10 m³，质量 m = 10000 kg，比热 cp = 4180 J/(kg·K)）
#   在停机保温期间向环境自然散热。由集总参数能量守恒可得一阶常微分方程（ODE）：
#       D(T) ~ -(T - T_amb) / tau
#   其中 tau = (m * cp) / (U * A) = 3600 s（1 小时热惯性时间常数）。
#   解析解为：
#       T(t) = T_amb + (T0 - T_amb) * exp(-t / tau)
#   本示例系统验证：
#   （1）求解前动态模型体检 `check(m; tspan=..., dt=...)`；
#   （2）5 个典型时刻（0.25 h ~ 3.0 h）的终值精度对比；
#   （3）原生读取 `sol.times` 与 `T.trajectory`（201 点全轨迹），输出降温过程与瞬时散热功率曲线；
#   （4）水箱储热减少量 ΔE_stored 与梯形积分累计散热量 Q_loss 的能量守恒闭环 + `residuals(m)` 末步导数残差。
#
# 运行方式：
#   julia --project=. examples/03_dynamic_ode_tank.jl
# ==============================================================================

using Lura
using Printf

println("="^78)
println("示例 03 · 动态 ODE 仿真：蓄热水箱热惯性降温 D(T) ~ -(T - T_amb) / tau")
println("="^78)

# 物理参数设置（工业保温水箱）
const T0_VAL    = 353.15           # 初始水温 80.0 °C [K]
const T_AMB_VAL = 293.15           # 环境温度 20.0 °C [K]
const TAU_VAL   = 3600.0           # 热惯性时间常数 1.0 h [s]
const C_TH_VAL  = 10000.0 * 4180.0 # 水箱总热容 m*cp = 41.8 MJ/K [J/K]

# 1. 构建 Lura 动态模型（时间常数带单位 [s]）
m = Model("ThermalStorageTank")

@parameters m begin
    T_amb = T_AMB_VAL
    tau   = TAU_VAL, unit = "s"
end

@variables m begin
    T = T0_VAL
end

# 时间导数算子 D(T) 自动映射为 ESML der(T)
@equations m begin
    D(T) ~ -(T - T_amb) / tau
end

# 2. 求解前动态模型体检
rep = check(m; tspan=(0.0, 3600.0), dt=10.0)
@assert rep.ok && rep.mode == :simulate && rep.dof == 0
println("\n【1】求解前动态模型体检与结构概览：")
show(stdout, rep)
show(stdout, m)

# 3. 多工况终值校验（数值解 vs 指数解析解）
checkpoints_s = [900.0, 1800.0, 3600.0, 7200.0, 10800.0]

println("\n【2】水箱多时刻降温对比（数值解 vs 解析解）：")
println("  时间 t (s)   |  时间 (h)  |  Lura 数值解 (K)  |  解析解 (K)     |  绝对误差 (K)  |  水温 (°C)")
println("  " * "-"^88)

max_cp_err, last_sol = let err_max = 0.0, sol_last = nothing
    for t_end in checkpoints_s
        sol = solve!(m; tspan=(0.0, t_end), dt=10.0, disp=false)
        @assert sol.ok "时刻 t=$(t_end)s ODE 求解失败"

        T_num = value(T)
        T_ref = T_AMB_VAL + (T0_VAL - T_AMB_VAL) * exp(-t_end / TAU_VAL)
        err = abs(T_num - T_ref)
        err_max = max(err_max, err)
        sol_last = sol

        @printf("  %10.1f   |  %6.2f    |  %14.6f   |  %12.6f   |  %11.3e   |  %6.2f\n",
            t_end, t_end / 3600.0, T_num, T_ref, err, T_num - 273.15)
        @assert err < 1e-2 "时刻 t=$(t_end)s 数值误差过大：$(err) K"
    end
    (err_max, sol_last)
end

# 4. 直接读取 sol.times 与 T.trajectory 完成 201 点全轨迹精度、趋势剖面与能量守恒闭环校验
t_vec = last_sol.times
T_vec = T.trajectory
@assert !isempty(t_vec) && length(t_vec) == length(T_vec) && length(t_vec) >= 100
@assert isapprox(T_vec[end], value(T); atol=1e-12)

errs_traj = [abs(T_vec[i] - (T_AMB_VAL + (T0_VAL - T_AMB_VAL) * exp(-t_vec[i] / TAU_VAL))) for i in eachindex(t_vec)]
rmse_traj = sqrt(sum(e^2 for e in errs_traj) / length(errs_traj))
max_traj  = maximum(errs_traj)
@assert max_traj < 1e-2

# 梯形数值积分累计散热量 Q_loss = ∫ (C_th / tau) * (T(t) - T_amb) dt vs 储热减少量 ΔE = C_th * (T0 - T_end)
Q_loss_J = let acc = 0.0
    for i in 1:(length(t_vec) - 1)
        dt_i = t_vec[i + 1] - t_vec[i]
        q1 = (C_TH_VAL / TAU_VAL) * (T_vec[i]     - T_AMB_VAL)
        q2 = (C_TH_VAL / TAU_VAL) * (T_vec[i + 1] - T_AMB_VAL)
        acc += 0.5 * (q1 + q2) * dt_i
    end
    acc
end
dE_stored_J = C_TH_VAL * (T_vec[1] - T_vec[end])
rel_energy_err = abs(Q_loss_J - dE_stored_J) / dE_stored_J
@assert rel_energy_err < 1e-3 "动态散热能量守恒相对误差超限：$(rel_energy_err)"

println("\n【3】3 小时完整轨迹关键节点与瞬时散热功率剖面（采样自 $(length(t_vec)) 点轨迹）：")
println("  时间 (h) |  水温 (°C) | 瞬时散热 (kW) |  降温温度条 (20°C -> 80°C)")
println("  " * "-"^74)
for idx in round.(Int, range(1, length(t_vec); length=7))
    t_h  = t_vec[idx] / 3600.0
    T_c  = T_vec[idx] - 273.15
    q_kw = (C_TH_VAL / TAU_VAL) * (T_vec[idx] - T_AMB_VAL) / 1e3
    bars = clamp(round(Int, (T_c - 20.0) / 60.0 * 28), 0, 28)
    @printf("   %5.2f   |   %6.2f   |    %7.2f    |  |%s%s|\n",
        t_h, T_c, q_kw, repeat("█", bars), repeat("·", 28 - bars))
end

println("\n【4】全轨迹误差、能量守恒闭环与动态末步残差：")
@printf("  轨迹采样点数           = %d 点（t ∈ [%.1f s, %.1f s]）\n", length(t_vec), t_vec[1], t_vec[end])
@printf("  全轨迹均方根误差 RMSE  = %.3e K | 最大误差 = %.3e K\n", rmse_traj, max_traj)
@printf("  水箱储热减少量 ΔE      = %8.3f MJ\n", dE_stored_J / 1e6)
@printf("  积分累计散热量 Q_loss  = %8.3f MJ  (能量守恒相对误差 %.4f%%)\n", Q_loss_J / 1e6, rel_energy_err * 100.0)

rt_ode = residuals(m; atol=1e-2)
@assert rt_ode.all_satisfied
show(stdout, rt_ode)

# 5. 导出动态仿真任务对应的标准 ESML-T 代码片段与 LaTeX 微分方程渲染检验
latex_ode = sprint(show, MIME"text/latex"(), m)
@assert occursin("\\frac{dT}{dt}", latex_ode) && occursin("\\begin{aligned}", latex_ode)
println("\n【5】自动生成的 ESML-T v3.0 动态仿真代码（tspan = 0 .. 3600 s，LaTeX 渲染已通过 \\frac{dT}{dt}）：")
for line in split(to_esml(m; tspan=(0.0, 3600.0)), '\n')
    println("  ", line)
end

# 6. 进阶：双级串联蓄热水箱向量 ODE 耦合系统（T_stg[1:2] + value(T_stg)）
println("\n【6】进阶：双级串联蓄热水箱向量耦合 ODE（T_stg[1:2] vs 二阶解析解）：")
const TAU1_VAL = 1800.0
const TAU2_VAL = 3600.0
const T1_INIT  = 353.15
const T2_INIT  = 333.15

m_cas = Model("TwoStageThermalTank")
@parameters m_cas begin
    T_env = T_AMB_VAL
    tau1  = TAU1_VAL, unit = "s"
    tau2  = TAU2_VAL, unit = "s"
end
@variables m_cas begin
    T_stg[1:2] = [T1_INIT, T2_INIT]
end
@equations m_cas begin
    D(T_stg[1]) ~ -(T_stg[1] - T_env) / tau1
    D(T_stg[2]) ~  (T_stg[1] - T_stg[2]) / tau2
end

sol_cas = solve!(m_cas; tspan=(0.0, 3600.0), dt=10.0, disp=false)
@assert sol_cas.ok && length(sol_cas.times) == length(T_stg[1].trajectory) == length(T_stg[2].trajectory)
T_cas_num = value(T_stg)   # 向量多重分发直接读取全部状态变量终值

t_cas = 3600.0
T1_ref_cas = T_AMB_VAL + (T1_INIT - T_AMB_VAL) * exp(-t_cas / TAU1_VAL)
T2_ref_cas = T_AMB_VAL + (T2_INIT - T_AMB_VAL) * exp(-t_cas / TAU2_VAL) +
             (T1_INIT - T_AMB_VAL) * (TAU1_VAL / (TAU1_VAL - TAU2_VAL)) * (exp(-t_cas / TAU1_VAL) - exp(-t_cas / TAU2_VAL))
err_cas = max(abs(T_cas_num[1] - T1_ref_cas), abs(T_cas_num[2] - T2_ref_cas))
@assert err_cas < 1e-2 "双级串联蓄热水箱耦合 ODE 误差超限：$(err_cas) K"

@printf("  t = 3600 s | 上游水箱 T_stg[1] = %.4f K [解析 %.4f K] | 下游水箱 T_stg[2] = %.4f K [解析 %.4f K] | 最大误差 %.3e K\n",
    T_cas_num[1], T1_ref_cas, T_cas_num[2], T2_ref_cas, err_cas)

@printf("\n[PASS] 示例 03 全部校验通过（单箱最大误差 %.3e K，%d 点全轨迹能量守恒误差 %.4f%%，双级串联误差 %.3e K）。\n",
    max_cp_err, length(t_vec), rel_energy_err * 100.0, err_cas)
