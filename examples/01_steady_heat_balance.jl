# ==============================================================================
# 示例 01：稳态热平衡 + 非线性 LMTD + Unicode 符号 + show + ESML v3.0 XML 导出
# ==============================================================================
# 场景说明：
#   工业余热回收逆流管壳式换热器稳态设计与热力校核。
#   给定冷/热两侧质量流量、比热容、入口温度、设计传热负荷 Q_dot 与总传热系数 U_hx，
#   使用 Unicode 工程符号（ΔT1、ΔT2、ΔT_lm）联立能量守恒与非线性对数平均温差（LMTD）方程：
#     - 求解冷/热出口温度 T_h_out / T_c_out、对数平均温差 ΔT_lm 与所需换热面积 A_hx；
#     - 用解析解与逆流换热器 ε-NTU（效能-传热单元数）理论进行双重热力交叉校验；
#     - 演示求解前静态体检 check(m)、求解后残差表 residuals(m) 与 sol[var] 索引；
#     - 演示终端 show(m) / show(sol)、Jupyter/Pluto HTML 与 LaTeX 三模富展示及 ESML v3.0 XML 导出。
#
# 运行方式：
#   julia --project=. examples/01_steady_heat_balance.jl
# ==============================================================================

using Lura
using Printf

println("="^78)
println("示例 01 · 稳态换热器热平衡（非线性 LMTD + ε-NTU 校核）+ show + ESML v3.0 XML")
println("内置 ESML 求解引擎版本：", engine_version(), " (C-ABI ", abi_version(), ")")
println("="^78)

# 1. 创建本地求解模型（默认 backend = LocalBackend()，走本地社区运行库）
m = Model("HeatExchangerLMTD"; backend=LocalBackend())

# 2. 声明物理参数
@parameters m begin
    m_h    = 2.5        # 热流体质量流量 [kg/s]
    cp_h   = 4180.0     # 热流体定压比热容 [J/(kg·K)]
    T_h_in = 420.0      # 热流体入口温度 [K] (146.85 °C)
    m_c    = 5.0        # 冷流体质量流量 [kg/s]
    cp_c   = 4180.0     # 冷流体定压比热容 [J/(kg·K)]
    T_c_in = 300.0      # 冷流体入口温度 [K] (26.85 °C)
    Q_dot  = 261250.0   # 换热器设计传热负荷 [W] (261.25 kW)
    U_hx   = 850.0      # 总传热系数 [W/(m²·K)]
end

# 3. 声明稳态状态变量（原生支持 Unicode 工程符号 ΔT1、ΔT2、ΔT_lm）
@variables m begin
    T_h_out = 390.0     # 热流体出口温度 [K]
    T_c_out = 315.0     # 冷流体出口温度 [K]
    ΔT1     = 105.0     # 逆流热端温差 T_h_in - T_c_out [K]
    ΔT2     = 90.0      # 逆流冷端温差 T_h_out - T_c_in [K]
    ΔT_lm   = 98.0      # 对数平均温差 LMTD [K]
    A_hx    = 3.0       # 所需换热面积 [m²]
end

# 4. 声明非线性稳态方程组（log 对 AbstractLuraNode 多重分发）
@equations m begin
    m_h * cp_h * (T_h_in - T_h_out) ~ Q_dot
    m_c * cp_c * (T_c_out - T_c_in) ~ Q_dot
    ΔT1 ~ T_h_in - T_c_out
    ΔT2 ~ T_h_out - T_c_in
    ΔT_lm * log(ΔT1 / ΔT2) ~ ΔT1 - ΔT2
    U_hx * A_hx * ΔT_lm ~ Q_dot
end

# 5. 求解前静态模型体检（检查自由度 dof 与 ESML 语法内核预检）
rep = check(m)
@assert rep.ok && rep.dof == 0 && rep.kernel_ok "静态模型预检未通过"
println("\n【1】求解前模型体检 check(m)：")
show(stdout, rep)

# 6. 执行本地稳态求解
sol = solve!(m; disp=true)
@assert sol.ok "稳态换热器非线性热平衡求解失败"

# 7. 解析解 + 逆流 ε-NTU 理论双重交叉校验 & residuals(m) 残差表
T_h_ref  = 420.0 - 261250.0 / (2.5 * 4180.0)   # 395.0 K
T_c_ref  = 300.0 + 261250.0 / (5.0 * 4180.0)   # 312.5 K
dT1_ref  = 420.0 - T_c_ref                     # 107.5 K
dT2_ref  = T_h_ref - 300.0                     # 95.0 K
LMTD_ref = (dT1_ref - dT2_ref) / log(dT1_ref / dT2_ref)
A_hx_ref = 261250.0 / (850.0 * LMTD_ref)

@assert isapprox(value(T_h_out), T_h_ref;  atol=1e-6)
@assert isapprox(value(T_c_out), T_c_ref;  atol=1e-6)
@assert isapprox(value(ΔT1),     dT1_ref;  atol=1e-6)
@assert isapprox(value(ΔT2),     dT2_ref;  atol=1e-6)
@assert isapprox(value(ΔT_lm),   LMTD_ref; atol=1e-6)
@assert isapprox(value(A_hx),    A_hx_ref; atol=1e-6)

# 验证 SolveResult 对象与变量名两种索引方式
@assert isapprox(sol[T_h_out], value(T_h_out); atol=1e-12)
@assert isapprox(sol["ΔT_lm"], value(ΔT_lm);   atol=1e-12)

# 逆流换热器 ε-NTU 理论校核：ε = (1 - exp(-NTU*(1 - Cr))) / (1 - Cr*exp(-NTU*(1 - Cr)))
C_h     = 2.5 * 4180.0
C_c     = 5.0 * 4180.0
C_min   = min(C_h, C_c)
C_r     = C_min / max(C_h, C_c)
NTU     = 850.0 * value(A_hx) / C_min
eps_ntu = (1.0 - exp(-NTU * (1.0 - C_r))) / (1.0 - C_r * exp(-NTU * (1.0 - C_r)))
eps_mod = 261250.0 / (C_min * (420.0 - 300.0))
@assert isapprox(eps_ntu, eps_mod; atol=1e-6) "ε-NTU 理论效能与模型传热效能不一致"

rt = residuals(m)
@assert rt.all_satisfied && rt.max_abs_residual < 1e-6

println("\n【2】解析解与 ε-NTU 双重热力校核通过：")
@printf("  热流体出口温度 T_h_out = %7.3f K (%6.2f °C)  [解析值 %7.3f K]\n", value(T_h_out), value(T_h_out) - 273.15, T_h_ref)
@printf("  冷流体出口温度 T_c_out = %7.3f K (%6.2f °C)  [解析值 %7.3f K]\n", value(T_c_out), value(T_c_out) - 273.15, T_c_ref)
@printf("  逆流端温差   ΔT1 / ΔT2 = %6.2f K / %6.2f K  [解析值 %6.2f / %6.2f K]\n", value(ΔT1), value(ΔT2), dT1_ref, dT2_ref)
@printf("  对数平均温差   ΔT_lm   = %7.4f K             [解析值 %7.4f K]\n", value(ΔT_lm), LMTD_ref)
@printf("  所需换热面积   A_hx    = %7.4f m²            [解析值 %7.4f m²]\n", value(A_hx), A_hx_ref)
@printf("  ε-NTU 交叉校核         : NTU = %.4f, C_r = %.2f, ε_NTU = %.6f vs ε_模型 = %.6f\n", NTU, C_r, eps_ntu, eps_mod)

println("\n【3】求解后精确残差表 residuals(m)：")
show(stdout, rt)

# 8. 变工况结垢灵敏度分析（零重建复用单模型：传热系数衰减 20%，所需面积应精确扩大 25%）
U_clean = U_hx.val
A_clean = value(A_hx)
U_hx.val = 0.8 * U_clean   # 模拟结垢导致 U_hx: 850 -> 680 W/(m²·K)
sol_foul = solve!(m; disp=false)
@assert sol_foul.ok
A_foul = value(A_hx)
@assert isapprox(A_foul / A_clean, 1.25; atol=1e-6) "结垢 20% 后所需面积比应精确为 1.25"
@printf("\n【4】结垢灵敏度分析（U_hx: %.0f -> %.0f W/(m²·K)，零重建复算）：A_hx = %.4f -> %.4f m²（增幅 +%.1f%%）\n",
    U_clean, U_hx.val, A_clean, A_foul, (A_foul / A_clean - 1.0) * 100.0)
# 复原至设计工况供后续展示与标准导出
U_hx.val = U_clean
sol = solve!(m; disp=false)
@assert sol.ok && isapprox(value(A_hx), A_clean; atol=1e-9)

# 9. 终端文本 show 与 Jupyter/Pluto HTML 多重分发展示
println("\n【5】终端 show(m) 与 show(sol) 总览：")
show(stdout, m)
println("  求解摘要：", sol)

html_m    = sprint(show, MIME"text/html"(), m)
html_sol  = sprint(show, MIME"text/html"(), sol)
latex_m   = sprint(show, MIME"text/latex"(), m)
latex_sol = sprint(show, MIME"text/latex"(), sol)
@assert occursin("Lura.Model", html_m) && occursin("HeatExchangerLMTD", html_m)
@assert occursin("ΔT_lm", html_m) && !occursin("<script>", html_m)
@assert occursin("SolveResult", html_sol) || occursin("steady", html_sol)
@assert occursin("\\begin{aligned}", latex_m) && occursin("\\Delta", latex_m)
@assert occursin("\\begin{aligned}", latex_sol) && occursin("\\Delta", latex_sol)
println("【6】Jupyter/Pluto 三模渲染检验通过：HTML (Model $(length(html_m)) B / SolveResult $(length(html_sol)) B) + LaTeX (Model $(length(latex_m)) B / SolveResult $(length(latex_sol)) B)。")

# 10. 标准 ESML v3.0 XML 导出并校验官方命名空间与完整文档结构
xml = to_xml(m)
expected_ns = "xmlns=\"https://www.ai4energy.cn/esml/v3\""
@assert occursin(expected_ns, xml) "导出的 XML 缺少标准命名空间 $(expected_ns)"
for tag in ("<esml ", "<model ", "<parameter ", "<variable ", "<equation", "<system ", "<task ")
    @assert occursin(tag, xml) "导出的 XML 缺少必需结构节点 $(tag)"
end
@assert occursin("log(", xml)

println("\n【7】标准 ESML v3.0 XML 导出预览（已校验 $(expected_ns) 与完整 7 类结构节点）：")
xml_lines = split(xml, '\n')
for line in xml_lines[1:min(16, length(xml_lines))]
    println("  ", line)
end
if length(xml_lines) > 16
    println("  ...（共 $(length(xml_lines)) 行，$(length(xml)) 字节）")
end

println("\n[PASS] 示例 01 全部校验通过。")
