# ==============================================================================
# 示例 05：工业园区 3 机组非线性经济调度优化（向量变量 P[1:3] + @objective Min）
# ==============================================================================
# 场景说明：
#   某综合能源工业园区微电网配置 3 台可控分布式电源机组，在满足母线负荷平衡 `sum(P) ~ P_load`
#   及各机组出力上下限的前提下，最小化总二次非线性燃料成本：
#       min  sum_{i=1}^3 (a[i] * P[i]^2 + b[i] * P[i] + c[i])
#       s.t. sum(P) ~ P_load
#            P_min[i] <= P[i] <= P_max[i]
#   采用 Lura.jl 原生向量变量 `P[1:3]` 与缩减空间精确等式匹配，演示四个经典调度场景：
#   （1）常规负荷 12.0 MW（内点解）：验证等微增率 KKT 条件（λ₁ = λ₂ = λ₃ = 11.600）与 check(m)；
#   （2）高峰负荷 16.0 MW（协同增发）：验证高负荷 3 机组协同增发；
#   （3）极限峰值 17.5 MW（边界激活）：高效机组 2 触及 8.0 MW 上限饱和，
#       验证有界 KKT 互补松弛条件（λ₂ = 15.200 < λ₁ = λ₃ = 15.933）；
#   （4）日内 8 时段负荷曲线滚动优化：复用单个 Model 实例在线修改 `P_load.val` 连续求解；
#   （5）低碳排放上限耦合约束：以具名 `@constraint` + 向量内积 `EF_COEF' * P_c <= E_cap` 量化减碳代价；
#   （6）低谷负荷 3.0 MW（下限激活验证）：验证缩减空间被消元机组严格遵守最小技术出力下限与有界 KKT 条件。
#
# 运行方式：
#   julia --project=. examples/05_park_economic_dispatch.jl
# ==============================================================================

using Lura
using Printf

println("="^78)
println("示例 05 · 工业园区 3 机组非线性经济调度优化（向量变量 P[1:3] + @objective Min）")
println("="^78)

const A_COEF = [1.2, 0.8, 1.5]   # 机组二次耗量系数 [百元/(MW²·h)]
const B_COEF = [3.0, 2.4, 3.6]   # 机组一次耗量系数 [百元/(MW·h)]
const C_COEF = [5.0, 6.0, 4.0]   # 机组空载固定成本 [百元/h]
const P_MIN  = [1.0, 1.0, 0.5]   # 机组最小技术出力 [MW]
const P_MAX  = [6.0, 8.0, 5.0]   # 机组额定出力上限 [MW]

cost_fn(p) = sum(A_COEF[i] * p[i]^2 + B_COEF[i] * p[i] + C_COEF[i] for i in 1:3)
marginal_cost(i, pi) = 2.0 * A_COEF[i] * pi + B_COEF[i]

# 构建可复用的园区经济调度模型（返回 Model、参数句柄与决策变量向量）
function build_park_dispatch_model(P_load_val::Float64, starts::Vector{Float64}; case_name::String="ParkDispatch")
    m = Model(case_name)

    @parameters m begin
        a[1:3] = A_COEF
        b[1:3] = B_COEF
        c[1:3] = C_COEF
        P_load = P_load_val
    end

    # 纯正 Julia 向量决策变量声明（含逐机组上下界与初值）
    @variables m begin
        P_MIN <= P[1:3] <= P_MAX, start = starts
    end

    # 功率平衡等式直接书写 `sum(P) ~ P_load`（内核缩减空间匹配精确执行至 1e-9+）
    @equations m begin
        sum(P) ~ P_load
    end

    # 二次非线性总运行成本最小化目标
    @objective m Min sum(a[i] * P[i]^2 + b[i] * P[i] + c[i] for i in 1:3)

    return (model=m, P_load=P_load, P=P)
end

function solve_park_dispatch(P_load_val::Float64, starts::Vector{Float64}; case_name::String="ParkDispatch")
    bundle = build_park_dispatch_model(P_load_val, starts; case_name=case_name)
    m, P = bundle.model, bundle.P

    rep = check(m)
    @assert rep.ok && rep.mode == :optimize && rep.dof == 2 "优化模型静态预检未通过"

    sol = solve!(m; disp=false)
    @assert sol.ok "工业园区经济调度优化求解失败"
    rt = residuals(m; atol=1e-4)
    @assert rt.all_satisfied "优化解未通过残差表校验（max_violation = $(rt.max_violation)）"

    pv = value(P)   # 向量多重分发 value(::AbstractArray{LuraVar})
    @assert pv == value.(P)

    return (
        model = m,
        sol   = sol,
        P     = pv,
        cost  = sol.objective,
        rt    = rt,
        rep   = rep,
    )
end

# ------------------------------------------------------------------------------
# 场景 1：常规负荷 12.0 MW（内点等微增率 KKT 最优解 vs 均分基准）
# ------------------------------------------------------------------------------
println("\n【场景 1】常规负荷 P_load = 12.0 MW（内点等微增率 KKT vs 均分基准）")
r1 = solve_park_dispatch(12.0, [3.0, 5.0, 2.0]; case_name="ParkMicrogrid12MW")
P1 = r1.P

lam_12 = (12.0 + sum(B_COEF ./ (2.0 .* A_COEF))) / sum(1.0 ./ (2.0 .* A_COEF))
P_kkt12 = [(lam_12 - B_COEF[i]) / (2.0 * A_COEF[i]) for i in 1:3]
cost_kkt12 = cost_fn(P_kkt12)
cost_eq12  = cost_fn([4.0, 4.0, 4.0])

@assert isapprox(sum(P1), 12.0; atol=1e-5)
@assert all(P_MIN[i] - 1e-5 <= P1[i] <= P_MAX[i] + 1e-5 for i in 1:3)
@assert abs(r1.cost - cost_kkt12) / cost_kkt12 < 1e-4
@assert r1.cost < cost_eq12

show(stdout, r1.rep)
labels = ("燃气轮机 CHP", "高效内燃机  ", "调峰燃料电池")
for i in 1:3
    @printf("  机组 %d (%s) 出力 = %7.4f MW [理论 KKT %7.4f MW] | 边际成本 λ_%d = %.4f\n",
        i, labels[i], P1[i], P_kkt12[i], i, marginal_cost(i, P1[i]))
end
@printf("  功率平衡校验：总出力 = %.6f MW (残差 %.2e) | 耗时 %.2f ms\n", sum(P1), r1.rt.max_abs_residual, r1.sol.elapsed_ms)
@printf("  成本对比：均分基准 %.4f -> Lura 优化 %.6f（理论最优 %.6f，相对差距 %.5f%%，节能 %.2f%%）\n",
    cost_eq12, r1.cost, cost_kkt12, abs(r1.cost - cost_kkt12) / cost_kkt12 * 100,
    (cost_eq12 - r1.cost) / cost_eq12 * 100)

# ------------------------------------------------------------------------------
# 场景 2：高峰负荷 16.0 MW（3 台机组协同增发）
# ------------------------------------------------------------------------------
println("\n【场景 2】高峰负荷 P_load = 16.0 MW（3 机组协同增发校验）")
r2 = solve_park_dispatch(16.0, [4.5, 7.0, 3.5]; case_name="ParkMicrogrid16MW")
P2 = r2.P
cost_naive16 = cost_fn([5.5, 6.0, 4.5])

@assert isapprox(sum(P2), 16.0; atol=1e-5)
@assert all(P_MIN[i] - 1e-5 <= P2[i] <= P_MAX[i] + 1e-5 for i in 1:3)
@assert r2.cost < cost_naive16

@printf("  机组 1 = %7.4f MW ∈ [1.0, 6.0] | 机组 2 = %7.4f MW ∈ [1.0, 8.0] | 机组 3 = %7.4f MW ∈ [0.5, 5.0]\n",
    P2[1], P2[2], P2[3])
@printf("  功率平衡校验：总出力 = %.6f MW | 最优成本 = %.4f（低于经验分配 %.4f，耗时 %.2f ms）\n",
    sum(P2), r2.cost, cost_naive16, r2.sol.elapsed_ms)

# ------------------------------------------------------------------------------
# 场景 3：极限峰值 17.5 MW（边界激活 KKT 验证：高效机组 2 顶满上限 8.0 MW）
# ------------------------------------------------------------------------------
println("\n【场景 3】极限峰值 P_load = 17.5 MW（有界 KKT 互补松弛：机组 2 触及上限 8.0 MW）")
r3 = solve_park_dispatch(17.5, [5.2, 7.9, 4.0]; case_name="ParkMicrogrid175MW")
P3 = r3.P

P2_kkt175 = 8.0
lam_175   = (17.5 - P2_kkt175 + B_COEF[1] / (2.0 * A_COEF[1]) + B_COEF[3] / (2.0 * A_COEF[3])) /
            (1.0 / (2.0 * A_COEF[1]) + 1.0 / (2.0 * A_COEF[3]))
P_kkt175  = [(lam_175 - B_COEF[1]) / (2.0 * A_COEF[1]), P2_kkt175, (lam_175 - B_COEF[3]) / (2.0 * A_COEF[3])]
cost_kkt175 = cost_fn(P_kkt175)

lam1_3, lam2_3, lam3_3 = marginal_cost(1, P3[1]), marginal_cost(2, P3[2]), marginal_cost(3, P3[3])

@assert isapprox(sum(P3), 17.5; atol=1e-4)
@assert P3[2] >= 7.95 && P3[2] <= 8.0 + 1e-4 "极限负荷下高效机组 2 应触及 8.0 MW 上限"
@assert lam2_3 < min(lam1_3, lam3_3) "上限激活时，机组 2 边际成本应严格低于未饱和机组"
@assert abs(r3.cost - cost_kkt175) / cost_kkt175 < 1e-3

@printf("  机组 1 (未饱和)    出力 = %7.4f MW [理论 %7.4f MW] | 边际成本 λ₁ = %.4f\n", P3[1], P_kkt175[1], lam1_3)
@printf("  机组 2 (上限激活!) 出力 = %7.4f MW [理论 %7.4f MW] | 边际成本 λ₂ = %.4f (< λ₁, λ₃)\n", P3[2], P_kkt175[2], lam2_3)
@printf("  机组 3 (未饱和)    出力 = %7.4f MW [理论 %7.4f MW] | 边际成本 λ₃ = %.4f\n", P3[3], P_kkt175[3], lam3_3)
@printf("  功率平衡校验：总出力 = %.6f MW | 最优成本 = %.6f（理论有界 KKT %.6f，偏差 %.5f%%，耗时 %.2f ms）\n",
    sum(P3), r3.cost, cost_kkt175, abs(r3.cost - cost_kkt175) / cost_kkt175 * 100, r3.sol.elapsed_ms)

# ------------------------------------------------------------------------------
# 场景 4：日内 8 时段负荷滚动扫描（零重建复用单个 Lura.Model，在线修改 P_load.val）
# ------------------------------------------------------------------------------
println("\n【场景 4】日内 8 时段负荷滚动经济调度（零重建复用单模型在线修改参数）")
println("  时段    | 负荷 (MW) |  机组1 (MW) |  机组2 (MW) |  机组3 (MW) | 边际电价 λ | 时段成本 (百元) | 耗时 (ms)")
println("  " * "-"^98)

diurnal = [
    ("00-03h",  8.0),
    ("03-06h", 10.0),
    ("06-09h", 12.0),
    ("09-12h", 15.0),
    ("12-15h", 17.5),
    ("15-18h", 16.0),
    ("18-21h", 13.0),
    ("21-24h",  9.5),
]

sweep_bundle = build_park_dispatch_model(8.0, [2.5, 4.0, 1.5]; case_name="ParkDiurnalSweep")
m_sw, p_load_param, P_sw = sweep_bundle.model, sweep_bundle.P_load, sweep_bundle.P

daily_cost_3h, total_ms = let acc_cost = 0.0, acc_ms = 0.0
    for (slot, load_mw) in diurnal
        p_load_param.val = load_mw
        s = solve!(m_sw; disp=false)
        @assert s.ok "时段 $(slot) ($(load_mw) MW) 调度失败"
        pv = value(P_sw)
        @assert isapprox(sum(pv), load_mw; atol=1e-4)
        @assert all(P_MIN[i] - 1e-4 <= pv[i] <= P_MAX[i] + 1e-4 for i in 1:3)
        lam_sys = marginal_cost(1, pv[1])
        acc_cost += s.objective * 3.0   # 每时段 3 小时
        acc_ms   += s.elapsed_ms
        @printf("  %-7s |   %5.1f   |    %6.3f   |    %6.3f   |    %6.3f   |   %6.3f   |     %8.2f    |   %5.2f\n",
            slot, load_mw, pv[1], pv[2], pv[3], lam_sys, s.objective * 3.0, s.elapsed_ms)
    end
    (acc_cost, acc_ms)
end
@printf("  全天 24 小时总优化成本 = %.2f 百元（8 次连续非线性优化总耗时 %.2f ms）\n", daily_cost_3h, total_ms)

# ------------------------------------------------------------------------------
# 场景 5：低碳约束非线性经济调度（叠加园区碳排放上限不等式 sum(ef[i]*P[i]) <= 5.0 tCO2/h）
# ------------------------------------------------------------------------------
println("\n【场景 5】低碳约束非线性经济调度（12.0 MW 负荷 + 碳排上限 E_cap = 5.0 tCO₂/h）")
const EF_COEF = [0.45, 0.60, 0.15]   # 各机组单位发电碳排放强度 [tCO2/MWh]
em_base = sum(EF_COEF .* P1)

m_carb = Model("ParkLowCarbon12MW")
@parameters m_carb begin
    a[1:3]  = A_COEF
    b[1:3]  = B_COEF
    c[1:3]  = C_COEF
    ef[1:3] = EF_COEF
    P_load  = 12.0
    E_cap   = 5.0
end
@variables m_carb begin
    P_MIN <= P_c[1:3] <= P_MAX, start = [3.0, 5.0, 2.0]
end
@equations m_carb begin
    sum(P_c) ~ P_load
end
# 演示具名约束 @constraint 与纯正 Julia 向量转置内积 `EF_COEF' * P_c`
@constraint(m_carb, carbon_cap, EF_COEF' * P_c <= E_cap)
@objective m_carb Min sum(a[i] * P_c[i]^2 + b[i] * P_c[i] + c[i] for i in 1:3)

sol_carb = solve!(m_carb; disp=false)
@assert sol_carb.ok
P_carb = value(P_c)
em_carb = sum(EF_COEF .* P_carb)
@assert isapprox(sum(P_carb), 12.0; atol=1e-4)
@assert em_carb <= 5.0 + 5e-3 "碳排约束未满足：$(em_carb) > 5.0"
@assert P_carb[3] > P1[3] + 0.5 "碳约束激活后低排放燃料电池机组 3 应显著增发"
@assert sol_carb.objective > r1.cost

abatement_cost = (sol_carb.objective - r1.cost) / (em_base - em_carb)
@printf("  无碳约束基线：P = [%.3f, %.3f, %.3f] MW | 碳排 = %.3f tCO₂/h | 成本 = %.4f 百元/h\n",
    P1[1], P1[2], P1[3], em_base, r1.cost)
@printf("  低碳约束优化：P = [%.3f, %.3f, %.3f] MW | 碳排 = %.3f tCO₂/h | 成本 = %.4f 百元/h (耗时 %.2f ms)\n",
    P_carb[1], P_carb[2], P_carb[3], em_carb, sol_carb.objective, sol_carb.elapsed_ms)
@printf("  减排成效    ：燃料电池增发 +%.3f MW，减碳 %.3f tCO₂/h，隐含边际减碳成本 %.2f 百元/tCO₂\n",
    P_carb[3] - P1[3], em_base - em_carb, abatement_cost)

# ------------------------------------------------------------------------------
# 场景 6：低谷负荷 3.0 MW（下限激活 KKT：验证缩减空间被消元状态变量严格守住下界）
# ------------------------------------------------------------------------------
println("\n【场景 6】低谷负荷 P_load = 3.0 MW（下限激活 KKT：机组 1/3 严格守住最小技术出力下界）")
r6 = solve_park_dispatch(3.0, [1.0, 1.5, 0.5]; case_name="ParkMicrogrid3MW")
P6 = r6.P
P_kkt3 = [1.0, 1.5, 0.5]
cost_kkt3 = cost_fn(P_kkt3)
lam1_6, lam2_6, lam3_6 = marginal_cost(1, P6[1]), marginal_cost(2, P6[2]), marginal_cost(3, P6[3])

@assert isapprox(sum(P6), 3.0; atol=1e-4)
@assert all(P_MIN[i] - 1e-4 <= P6[i] <= P_MAX[i] + 1e-4 for i in 1:3) "低谷负荷下所有机组（含被消元状态机组）必须严格满足最小技术出力下界"
@assert isapprox(P6[1], 1.0; atol=1e-2) && isapprox(P6[2], 1.5; atol=1e-2) && isapprox(P6[3], 0.5; atol=1e-2)
@assert lam2_6 < min(lam1_6, lam3_6) "下限激活时，未触界机组 2 边际成本应低于触底机组 1 与机组 3"
@assert abs(r6.cost - cost_kkt3) / cost_kkt3 < 1e-3

@printf("  机组 1 (下限激活!) 出力 = %7.4f MW [理论 %7.4f MW] | 边际成本 λ₁ = %.4f\n", P6[1], P_kkt3[1], lam1_6)
@printf("  机组 2 (自由调节)  出力 = %7.4f MW [理论 %7.4f MW] | 边际成本 λ₂ = %.4f (< λ₁, λ₃)\n", P6[2], P_kkt3[2], lam2_6)
@printf("  机组 3 (下限激活!) 出力 = %7.4f MW [理论 %7.4f MW] | 边际成本 λ₃ = %.4f\n", P6[3], P_kkt3[3], lam3_6)
@printf("  功率平衡校验：总出力 = %.6f MW | 最优成本 = %.6f（理论有界 KKT %.6f，偏差 %.5f%%，耗时 %.2f ms）\n",
    sum(P6), r6.cost, cost_kkt3, abs(r6.cost - cost_kkt3) / cost_kkt3 * 100, r6.sol.elapsed_ms)

println("\n【模型展示】场景 1 模型结构：")
show(stdout, r1.model)

println("[PASS] 示例 05 全部校验通过（向量变量 P[1:3] + value(P) + 6 大工况 KKT/滚动/低碳/低谷下界全通过）。")
