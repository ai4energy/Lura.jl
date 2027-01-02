# ==============================================================================
# 示例 02：自动单位换算（MPa / kPa / kPag / bar / degC / deltaK / kJ/kg）与量纲防错
# ==============================================================================
# 场景说明：
#   完全基于 Lura.Model 宏声明式接口，演示 ESML v3.0 物理量纲引擎的完整工程能力：
#   （1）混合压力自动换算：绝压 1.6 MPa - 350 kPa -> 1250.0 kPa（附带单位边界校验）；
#       工程表压 1500 kPag（自动叠加标准大气压 101.325 kPa）- 2.0 bar -> 1401.325 kPa 绝压；
#   （2）仿射摄氏温标、单位别名规范化与合法温差运算：
#       "°C" 自动规范化为 "degC"，25.0 degC -> 298.15 K，85.0 degC -> 358.15 K，
#       且 25.0 degC + 60.0 deltaK -> 85.0 degC；
#   （3）比焓与跨物理量乘除自动合成：
#       3200 - 2450 kJ/kg -> 750000.0 J/kg；汽轮机 40 kg/s × 750 kJ/kg 自动合成 30.0 MW（零手工系数）；
#   （4）编译期量纲与仿射温标三重防错 + 带单位优化目标：
#        - 压力 [Pa] + 温度 [K] 触发 ESML-U001 量纲冲突拦截；
#        - 摄氏温度直接相加（degC + degC）与标量倍乘（2.0 * degC）触发 ESML-U002 拦截；
#        - 拼写错误/未知单位（如 "Kelvins"）严格拦截（ESML-U005），绝不静默剥离为无量纲；
#        - 带物理单位变量直接作为优化目标（min p [MPa]）零量纲冲突精确收敛。
#
# 运行方式：
#   julia --project=. examples/02_units_and_dimensions.jl
# ==============================================================================

using Lura
using Printf

println("="^78)
println("示例 02 · 自动单位换算（MPa/kPa/kPag/bar/degC/deltaK/kJ/kg/MW）与量纲防错")
println("="^78)

# ------------------------------------------------------------------------------
# 部分 A：全原生 Lura.Model 混合单位、跨量纲乘除合成与仿射单位自动换算
# ------------------------------------------------------------------------------
println("\n【部分 A】多物理量混合单位自动换算（含表压 kPag、温升 deltaK 与 kg/s × kJ/kg -> MW）")

m = Model("ThermalUnitsPlant")

@parameters m begin
    p_in    = 1.6,    unit = "MPa"      # 蒸汽入口绝压 1.6 MPa (= 1600 kPa)
    dp      = 350.0,  unit = "kPa"      # 管道与阀组压降 350 kPa
    p_gauge = 1500.0, unit = "kPag"     # 母管表压 1500 kPag (= 1601.325 kPa 绝压)
    dp_bar  = 2.0,    unit = "bar"      # 换热器压降 2.0 bar (= 200 kPa)
    T_amb   = 25.0,   unit = "°C"       # 别名 "°C" 自动规范化为标准 "degC" (= 298.15 K)
    T_sup   = 85.0,   unit = "degC"     # 供热出水温度 85.0 °C (= 358.15 K)
    dT_heat = 60.0,   unit = "deltaK"   # 加热温升 60.0 K（合法温差量纲）
    m_steam = 40.0,   unit = "kg/s"     # 汽轮机主蒸汽质量流量 40 kg/s
    h_in    = 3200.0, unit = "kJ/kg"    # 汽轮机入口蒸汽比焓 3200 kJ/kg
    h_out   = 2450.0, unit = "kJ/kg"    # 汽轮机排汽比焓 2450 kJ/kg
end
@assert T_amb.unit == "degC" "单位别名 °C 应自动规范化为 degC"

@variables m begin
    100.0 <= p_out <= 2000.0, start = 1000.0, unit = "kPa"  # 带单位变量上下界
    p_hdr_abs  = 1300.0,   unit = "kPa"   # 表压扣减压降后的绝对压力 [kPa]
    T_amb_K    = 300.0,    unit = "K"     # 自动换算为开尔文 K
    T_sup_K    = 350.0,    unit = "K"     # 自动换算为开尔文 K
    T_heated_C = 80.0,     unit = "degC"  # 合法仿射温升：degC + deltaK -> degC
    dh_J       = 500000.0, unit = "J/kg"  # 理想焓降，自动换算为 J/kg
    P_turb     = 20.0,     unit = "MW"    # 跨量纲乘除合成：kg/s * kJ/kg -> MW
end

@equations m begin
    p_out      ~ p_in - dp
    p_hdr_abs  ~ p_gauge - dp_bar
    T_amb_K    ~ T_amb
    T_sup_K    ~ T_sup
    T_heated_C ~ T_amb + dT_heat
    dh_J       ~ h_in - h_out
    P_turb     ~ m_steam * (h_in - h_out)
end

rep = check(m)
@assert rep.ok && rep.dof == 0 && rep.kernel_ok

sol = solve!(m; disp=true)
@assert sol.ok

# 直接用 value(...) 读取回写后的带单位变量值
@assert isapprox(value(p_out),      1250.0;   atol=1e-6)
@assert isapprox(value(p_hdr_abs),  1401.325; atol=1e-6)
@assert isapprox(value(T_amb_K),    298.15;   atol=1e-6)
@assert isapprox(value(T_sup_K),    358.15;   atol=1e-6)
@assert isapprox(value(T_heated_C), 85.0;     atol=1e-6)
@assert isapprox(value(dh_J),       750000.0; atol=1e-3)
@assert isapprox(value(P_turb),     30.0;     atol=1e-6)

# 跨单位 SI 一致性残差表校核（含带单位变量上下界校验）
rt = residuals(m)
@assert rt.all_satisfied && rt.max_abs_residual < 1e-5

println("\n  跨单位自动换算与量纲合成结果摘要：")
@printf("    绝压换算：1.6 MPa - 350 kPa             => p_out      = %10.3f kPa (∈ [100, 2000] kPa)\n", value(p_out))
@printf("    表压换算：1500 kPag - 2.0 bar           => p_hdr_abs  = %10.3f kPa (含 101.325 kPa 大气压)\n", value(p_hdr_abs))
@printf("    温标换算：25.0 °C(=degC) / 85.0 degC    => T_K        = %10.2f K / %.2f K (温差 %.2f K)\n",
    value(T_amb_K), value(T_sup_K), value(T_sup_K) - value(T_amb_K))
@printf("    合法温升：25.0 degC + 60.0 deltaK       => T_heated_C = %10.2f degC\n", value(T_heated_C))
@printf("    比焓换算：3200 - 2450 kJ/kg             => dh_J       = %10.1f J/kg\n", value(dh_J))
@printf("    量纲合成：40 kg/s × (3200 - 2450 kJ/kg) => P_turb     = %10.3f MW（零手工换算系数）\n", value(P_turb))

println("\n  SI 基准一致性残差表 residuals(m)：")
show(stdout, rt)

# ------------------------------------------------------------------------------
# 部分 B：跨量纲误加编译期防错（ESML-U001：压力 [Pa] + 温度 [K]）
# ------------------------------------------------------------------------------
println("\n【部分 B】跨量纲误加防错验证（压力 [Pa] + 温度 [K] -> ESML-U001）")
m_u1 = Model("DimensionGuard")
@parameters m_u1 begin
    p_sys = 101325.0, unit = "Pa"
    T_sys = 300.0,    unit = "K"
end
@variables m_u1 p_err = 100.0, unit = "Pa"
@equations m_u1 p_err ~ p_sys + T_sys

caught_u001 = Ref(false)
try
    solve!(m_u1)
catch err
    msg = sprint(showerror, err)
    println("  已成功拦截非法量纲相加：")
    println("    ", msg)
    @assert occursin("ESML-U001", msg) "期望捕获 ESML-U001 量纲冲突错误"
    caught_u001[] = true
end
@assert caught_u001[] "量纲冲突模型不应被静默求解通过"

# ------------------------------------------------------------------------------
# 部分 C：仿射温标物理防错（ESML-U002：禁止 degC + degC 及 2.0 * degC）
# ------------------------------------------------------------------------------
println("\n【部分 C】仿射温标物理防错验证（degC 非法相加/倍乘 -> ESML-U002）")

for (label, builder) in [
    ("两摄氏温度直接相加 (T1 + T2)", (T1, T2) -> T1 + T2),
    ("摄氏温度标量倍乘 (2.0 * T1)",   (T1, T2) -> 2.0 * T1),
]
    m_u2 = Model("AffineGuard")
    @parameters m_u2 begin
        T1 = 25.0, unit = "degC"
        T2 = 85.0, unit = "degC"
    end
    @variables m_u2 T_bad = 300.0, unit = "K"
    @equations m_u2 T_bad ~ builder(T1, T2)

    caught_u002 = Ref(false)
    try
        solve!(m_u2)
    catch err
        msg = sprint(showerror, err)
        println("  已成功拦截 [$(label)]：")
        println("    ", msg)
        @assert occursin("ESML-U002", msg) "期望捕获 ESML-U002 仿射温标非法运算错误"
        caught_u002[] = true
    end
    @assert caught_u002[] "非法仿射温度运算 [$(label)] 未被拦截"
end

# ------------------------------------------------------------------------------
# 部分 D：未知/拼错单位严检（ESML-U005）+ 带物理单位变量直接优化（min p [MPa]）
# ------------------------------------------------------------------------------
println("\n【部分 D】未知单位防呆拦截（ESML-U005）与带单位优化目标（min p [MPa]）")

m_u5 = Model("TypoUnitGuard")
@parameters m_u5 T_typo = 300.0, unit = "Kelvins"
@variables m_u5 T_out_typo = 300.0, unit = "Kelvins"
@equations m_u5 T_out_typo ~ T_typo

caught_u005 = Ref(false)
try
    solve!(m_u5)
catch err
    msg = sprint(showerror, err)
    println("  已成功拦截拼错单位 \"Kelvins\"（绝不静默降级为无量纲）：")
    println("    ", first(split(msg, '\n')))
    @assert occursin("ESML-U005", msg) || occursin("Kelvins", msg)
    caught_u005[] = true
end
@assert caught_u005[] "拼写错误单位 \"Kelvins\" 不应静默通过"

# 带物理单位变量直接作为优化目标（无需手工去量纲）
m_uopt = Model("PressureMinimizationMPa")
@variable(m_uopt, 1.0 <= p_opt <= 3.0, start = 2.0, unit = "MPa")
@objective m_uopt Min p_opt
sol_uopt = solve!(m_uopt; disp=false)
@assert sol_uopt.ok && isapprox(value(p_opt), 1.0; atol=1e-4)
@printf("  带单位优化目标 [min p_opt (MPa)] 收敛成功：p_opt = %.4f MPa (∈ [1.0, 3.0] MPa，耗时 %.2f ms)\n",
    value(p_opt), sol_uopt.elapsed_ms)

println("\n[PASS] 示例 02 全部校验通过（绝压/表压/仿射温标/比焓/功率换算 + U001/U002/U005 三防错 + 带单位优化）。")
