# ==============================================================================
# 示例 06：显式多任务 LuraTask + load_xml 双向回环 + remote=true / RemoteBackend
# ==============================================================================
# 场景说明：
#   （1）显式多任务调度（LuraTask / SimulateTask / OptimizeTask / SteadyTask）：
#       在同一 Lura.Model 上注册多个命名任务（cool_30s 与 cool_90s），通过 `run_task!` 与
#       `solve!(m; task=...)` 按名独立调度（严格不遮蔽 Julia 内置 `Base.Task`）；
#       并演示 `OptimizeTask` 与 `run_esml` 直接调度多任务 ESML-T 文档；
#   （2）load_xml 双向回环（内存字符串 + 磁盘 .xml 文件 + 带单位/优化约束模型）：
#       完整执行 `Model -> to_xml(xmlns=https://www.ai4energy.cn/esml/v3) -> 落盘 -> load_xml -> solve! -> to_xml`，
#       验证稳态锅炉、带单位减压阀与有界优化模型双向无损（误差 < 1e-9）；
#   （3）远端集群接入（remote=true / RemoteBackend + 唯一环境变量 ESML_SERVER_URL）：
#       演示本地 LocalBackend 与远端 RemoteBackend 的多重分发切换，验证无 ESML_SERVER_URL
#       安全拦截，并用离线 mock transport 全链路验证标准 3 步 `/v1/jobs` 异步协议与 Bearer 鉴权。
#
# 运行方式：
#   julia --project=. examples/06_esml_xml_and_remote.jl
# ==============================================================================

using Lura
using Printf

println("="^78)
println("示例 06 · 显式多任务 LuraTask + load_xml 双向回环 + remote=true 集群协议")
println("="^78)

# 确认 Lura.jl 未遮蔽 Julia 标准库协程类型 Base.Task
@assert Task === Base.Task "Lura.jl 不应遮蔽 Base.Task"
@assert Lura.Task === LuraTask

# ------------------------------------------------------------------------------
# 部分 A：显式多任务 LuraTask（SimulateTask + OptimizeTask + run_esml）
# ------------------------------------------------------------------------------
println("\n【部分 A】显式多任务 LuraTask 调度（SimulateTask / OptimizeTask / run_esml）")

m_buf = Model("ThermalBufferHub")
@parameters m_buf begin
    T_amb = 293.15, unit = "K"
    tau   = 30.0,   unit = "s"
end
@variables m_buf begin
    T = 353.15, unit = "K"
end
@equations m_buf begin
    D(T) ~ -(T - T_amb) / tau
end

# 在同一模型上显式注册多个命名仿真任务（含标准 ASCII 与中文/连字符工程任务名）
add_task!(m_buf, SimulateTask("cool_30s"; tspan=(0.0, 30.0), dt=0.5))
add_task!(m_buf, SimulateTask("cool_90s"; tspan=(0.0, 90.0), dt=1.0))
add_task!(m_buf, SimulateTask("蓄热冷却-30s"; tspan=(0.0, 30.0), dt=0.5))

# 支持 run_task!(m, name) 与 solve!(m; task=name) 两种调度方式
sol_30 = run_task!(m_buf, "cool_30s")
T_30   = value(T)
n_30   = length(sol_30.times)

sol_90 = solve!(m_buf; task="cool_90s")
T_90   = value(T)
n_90   = length(sol_90.times)

sol_cn = run_task!(m_buf, "蓄热冷却-30s")
T_cn   = value(T)

T_30_ref = 293.15 + 60.0 * exp(-1.0)
T_90_ref = 293.15 + 60.0 * exp(-3.0)
@assert sol_30.ok && sol_90.ok && sol_cn.ok
@assert isapprox(T_30, T_30_ref; atol=1e-2)
@assert isapprox(T_90, T_90_ref; atol=1e-2)
@assert isapprox(T_cn, T_30_ref; atol=1e-2)
@assert n_30 >= 100 && n_90 >= 100

@printf("  run_task!  [cool_30s]     (task=%s) => T = %.4f K [解析值 %.4f K, 轨迹 %d 点]\n", sol_30.task, T_30, T_30_ref, n_30)
@printf("  solve!     [cool_90s]     (task=%s) => T = %.4f K [解析值 %.4f K, 轨迹 %d 点]\n", sol_90.task, T_90, T_90_ref, n_90)
@printf("  run_task!  [蓄热冷却-30s] (中文/连字符) => T = %.4f K [解析值 %.4f K]\n", T_cn, T_30_ref)

# 验证多任务模型导出 XML 时完整保留全部已注册任务与标准命名空间
const ESML_NS = "xmlns=\"https://www.ai4energy.cn/esml/v3\""
xml_multi = to_xml(m_buf)
@assert occursin(ESML_NS, xml_multi) && occursin("cool_30s", xml_multi) && occursin("cool_90s", xml_multi)
println("  多任务 XML 导出校验：同时包含 [cool_30s] 与 [cool_90s] 任务节点（$(length(xml_multi)) 字节）。")

# 演示 OptimizeTask 显式注册与调度
m_opt = Model("ChillerLoadSplit")
@variables m_opt begin
    1.0 <= q1 <= 5.0, start = 2.0
    1.0 <= q2 <= 5.0, start = 2.0
end
@equations m_opt q1 + q2 ~ 6.0
@objective m_opt Min (q1 - 2.0)^2 + (q2 - 4.0)^2
add_task!(m_opt, OptimizeTask("opt_split"))
sol_opt_t = run_task!(m_opt, "opt_split")
@assert sol_opt_t.ok && isapprox(value(q1), 2.0; atol=1e-4) && isapprox(value(q2), 4.0; atol=1e-4)
@printf("  run_task!  [opt_split]             => q1 = %.4f, q2 = %.4f, obj = %.2e (耗时 %.2f ms)\n",
    value(q1), value(q2), sol_opt_t.objective, sol_opt_t.elapsed_ms)

# 同步展示 run_esml 直接调度标准 ESML v3.0 多系统文档（SteadyTask）
esml_hub = """
esml MultiTaskHub version "3.0"
model Design {
  param T_amb : Temperature [K] = 293.15
  param dT    : Temperature [K] = 60.0
  var T_init  : Temperature [K] init 300.0
  eq e1 : T_init = T_amb + dT
}
system S { inst d : Design }
task steady_design : steady (system=S) { obs d.T_init [K] }
"""
sol_esml = run_esml(esml_hub; task="steady_design")
@assert sol_esml.ok && isapprox(sol_esml["d.T_init [K]"], 353.15; atol=1e-6)
@printf("  run_esml   [steady_design]         => d.T_init = %.4f K (耗时 %.2f ms)\n",
    sol_esml["d.T_init [K]"], sol_esml.elapsed_ms)

# ------------------------------------------------------------------------------
# 部分 B：ESML v3.0 XML 双向回环（内存 + 磁盘文件 + 单位与优化约束回环）
# ------------------------------------------------------------------------------
println("\n【部分 B】ESML v3.0 XML 双向回环（内存字符串 + 磁盘 .xml 文件 + 单位/优化模型）")

m_orig = Model("BoilerRoundtrip")
@parameters m_orig begin
    m_fuel = 0.8        # 燃料流量 [kg/s]
    LHV    = 48000.0    # 燃料低位热值 [kJ/kg]
    eta_b  = 0.92       # 锅炉热效率 [-]
    h_in   = 420.0      # 给水比焓 [kJ/kg]
    h_out  = 2780.0     # 出口蒸汽比焓 [kJ/kg]
end
@variables m_orig begin
    Q_eff   = 30000.0   # 有效吸热功率 [kW]
    m_steam = 10.0      # 产汽量 [kg/s]
end
@equations m_orig begin
    Q_eff ~ m_fuel * LHV * eta_b
    m_steam * (h_out - h_in) ~ Q_eff
end

sol_orig = solve!(m_orig; disp=false)
@assert sol_orig.ok

xml_1 = to_xml(m_orig)
@assert occursin(ESML_NS, xml_1)

# 1) 磁盘 .xml 文件写入 -> load_xml(path) 与 run_esml(path) 双路验证
mktempdir() do tmpdir
    xml_path = joinpath(tmpdir, "boiler_roundtrip.xml")
    write(xml_path, xml_1)

    m_loaded   = load_xml(xml_path)
    sol_loaded = solve!(m_loaded; disp=false)
    sol_direct = run_esml(xml_path)

    @assert sol_loaded.ok && sol_direct.ok
    @assert isapprox(sol_loaded["Q_eff"],   value(Q_eff);   atol=1e-9)
    @assert isapprox(sol_loaded["m_steam"], value(m_steam); atol=1e-9)
    @assert isapprox(sol_direct["m.Q_eff"], value(Q_eff);   atol=1e-9)

    xml_2 = to_xml(m_loaded)
    @assert occursin(ESML_NS, xml_2)

    @printf("  [稳态锅炉] 正向求解   : Q_eff = %10.3f kW, m_steam = %.6f kg/s\n", value(Q_eff), value(m_steam))
    @printf("  [稳态锅炉] 磁盘回环   : Q_eff = %10.3f kW, m_steam = %.6f kg/s (误差 < 1e-9)\n",
        sol_loaded["Q_eff"], sol_loaded["m_steam"])
    println("  二次导出 XML 保持官方命名空间 $(ESML_NS)（$(length(xml_2)) 字节）。")
end

# 2) 验证带物理单位模型（MPa / kPa / degC）经 XML 双向回环无损恢复
m_unit_orig = Model("ValveUnitsRoundtrip")
@parameters m_unit_orig begin
    p_in = 1.6,   unit = "MPa"
    dp   = 350.0, unit = "kPa"
    T_c  = 25.0,  unit = "degC"
end
@variables m_unit_orig begin
    p_out = 1000.0, unit = "kPa"
    T_k   = 300.0,  unit = "K"
end
@equations m_unit_orig begin
    p_out ~ p_in - dp
    T_k   ~ T_c
end
xml_unit    = to_xml(m_unit_orig)
@assert occursin(ESML_NS, xml_unit)
m_unit_rt   = load_xml(xml_unit)
sol_unit_rt = solve!(m_unit_rt; disp=false)
@assert sol_unit_rt.ok
@assert isapprox(sol_unit_rt["p_out"], 1250.0; atol=1e-6)
@assert isapprox(sol_unit_rt["T_k"],   298.15; atol=1e-6)
@printf("  [带单位模型] XML 回环 : p_out = %.3f kPa, T_k = %.2f K（MPa/kPa/degC 量纲无损恢复）\n",
    sol_unit_rt["p_out"], sol_unit_rt["T_k"])

# 3) 验证有界优化模型经 XML 双向回环后上下界与最优解无损保留
xml_opt    = to_xml(m_opt)
m_opt_rt   = load_xml(xml_opt)
sol_opt_rt = solve!(m_opt_rt; disp=false)
@assert sol_opt_rt.ok
@assert isapprox(sol_opt_rt["q1"], value(q1); atol=1e-4)
@assert isapprox(sol_opt_rt["q2"], value(q2); atol=1e-4)
@printf("  [有界优化] XML 回环   : q1 = %.4f, q2 = %.4f, obj = %.2e（上下界与目标函数无损恢复）\n",
    sol_opt_rt["q1"], sol_opt_rt["q2"], sol_opt_rt.objective)

# 4) 验证多任务动态 ODE 模型经 XML 双向回环后精确保留各自 tspan（0..30s 与 0..90s 零重置）
m_buf_rt  = load_xml(xml_multi)
sol_rt_30 = run_task!(m_buf_rt, "cool_30s")
sol_rt_90 = run_task!(m_buf_rt, "cool_90s")
@assert sol_rt_30.ok && sol_rt_90.ok
@assert isapprox(sol_rt_30["T"], T_30_ref; atol=1e-2) "多任务 ODE XML 回环后 cool_30s 时域 tspan 丢失"
@assert isapprox(sol_rt_90["T"], T_90_ref; atol=1e-2) "多任务 ODE XML 回环后 cool_90s 时域 tspan 丢失"
@printf("  [多任务ODE] XML 回环  : cool_30s = %.4f K [%.4f K] | cool_90s = %.4f K [%.4f K]（tspan 精确无损恢复）\n",
    sol_rt_30["T"], T_30_ref, sol_rt_90["T"], T_90_ref)

# ------------------------------------------------------------------------------
# 部分 C：远端集群接入（remote=true / RemoteBackend + ESML_SERVER_URL + /v1/jobs）
# ------------------------------------------------------------------------------
println("\n【部分 C】远端集群模式（remote=true / RemoteBackend）与 /v1/jobs 三步协议验证")
println("  • 本地默认后端：LocalBackend()      -> 本地社区运行库（上限 ≤ 256 变量/方程、≤ 32 优化决策变量）")
println("  • 远端集群后端：RemoteBackend(url)  -> 标准 POST /v1/jobs -> GET /v1/jobs/{id} -> GET /v1/jobs/{id}/result")
println("  • 唯一环境变量：ENV[\"ESML_SERVER_URL\"] = \"https://your-esml-gateway.example.com\"")

# 1) 验证未配置 ESML_SERVER_URL 时立即拦截
caught_missing = Ref(false)
withenv("ESML_SERVER_URL" => nothing) do
    try
        Model("CloudParkNoHost"; remote=true)
    catch err
        msg = sprint(showerror, err)
        println("  防呆检验（未设 ESML_SERVER_URL）：已正确拦截 -> ", msg)
        @assert occursin("ESML_SERVER_URL", msg)
        caught_missing[] = true
    end
end
@assert caught_missing[]

# 2) 验证设置唯一环境变量 ESML_SERVER_URL 构造远端模型（不发起真实外网请求）
withenv("ESML_SERVER_URL" => "https://esml-solver.example.invalid") do
    m_rem = Model("LargeScaleGrid"; remote=true, timeout=120.0)
    @assert m_rem.remote === true
    @assert m_rem.backend isa RemoteBackend
    @assert m_rem.host == "https://esml-solver.example.invalid"
    println("  远端模型绑定成功：backend = RemoteBackend(", m_rem.host, ", timeout=", m_rem.timeout, " s)")
end

# 3) 使用离线 mock transport 全链路验证 RemoteBackend 多步轮询（queued -> running -> succeeded）与多重分发切换
trace = String[]
auth_seen = Ref(false)
poll_step = Ref(0)
mock_transport = function (method::String, url::String, headers, body)
    push!(trace, "$(method) $(url)")
    for (k, v) in headers
        if k == "Authorization" && v == "Bearer demo-token"
            auth_seen[] = true
        end
    end
    if method == "POST" && endswith(url, "/v1/jobs")
        return (202, "{\"id\":\"job-demo-01\",\"status\":\"queued\"}")
    elseif method == "GET" && endswith(url, "/v1/jobs/job-demo-01")
        poll_step[] += 1
        st = poll_step[] == 1 ? "running" : "succeeded"
        return (200, "{\"id\":\"job-demo-01\",\"status\":\"$(st)\"}")
    elseif method == "GET" && endswith(url, "/v1/jobs/job-demo-01/result")
        return (200, "{\"ok\":true,\"observables\":{\"m.P_gen\":500.0},\"details\":{\"kind\":\"steady\"}}")
    end
    return (404, "{\"error\":\"not found\"}")
end

rb = RemoteBackend(
    "https://esml-solver.example.invalid";
    api_key="demo-token",
    timeout=30.0,
    poll_interval=0.0,
    transport=mock_transport,
)
m_dispatch = Model("DispatchDemo"; backend=LocalBackend())
@parameters m_dispatch P_ref = 500.0
@variables m_dispatch P_gen = 400.0
@equations m_dispatch P_gen ~ P_ref

# 同一份模型代码零修改：先本地求解，再通过多重分发切至 RemoteBackend 求解
sol_loc = solve!(LocalBackend(), m_dispatch; disp=false)
sol_rem = solve!(rb, m_dispatch; disp=false)
@assert sol_loc.ok && sol_rem.ok
@assert isapprox(sol_loc["P_gen"], 500.0; atol=1e-9) && isapprox(value(P_gen), 500.0; atol=1e-9)
@assert length(trace) == 4 && poll_step[] == 2 && auth_seen[]
println("  同一模型 LocalBackend vs RemoteBackend 零修改多重分发一致，/v1/jobs 完整联调通过（Bearer 鉴权 = $(auth_seen[])）：")
for (i, step) in enumerate(trace)
    println("    [$(i)] ", step)
end

# 4) 验证远端作业失败终态（status="failed"）可被准确捕获并输出中文诊断
rb_fail = RemoteBackend(
    "https://esml-solver.example.invalid";
    timeout=10.0,
    poll_interval=0.0,
    transport=(mth, url, hdrs, body) -> mth == "POST" ?
        (202, "{\"id\":\"job-fail-01\",\"status\":\"queued\"}") :
        (200, "{\"id\":\"job-fail-01\",\"status\":\"failed\",\"error\":\"jacobian singular\"}"),
)
caught_remote_fail = Ref(false)
try
    solve!(rb_fail, m_dispatch; disp=false)
catch err
    msg = sprint(showerror, err)
    println("  远端异常终态拦截通过：", msg)
    @assert occursin("job-fail-01", msg) && occursin("failed", msg)
    caught_remote_fail[] = true
end
@assert caught_remote_fail[]

# 5) 验证远端同步返回 HTTP 200 但 ok=false 时绝不吞错伪造成功
rb_sync_err = RemoteBackend(
    "https://esml-solver.example.invalid";
    timeout=10.0,
    poll_interval=0.0,
    transport=(mth, url, hdrs, body) -> (200, "{\"ok\":false,\"observables\":{},\"message\":\"singular jacobian\"}"),
)
caught_sync_err = Ref(false)
try
    solve!(rb_sync_err, m_dispatch; disp=false)
catch err
    msg = sprint(showerror, err)
    println("  远端同步 ok=false 防吞错通过：", msg)
    @assert occursin("singular jacobian", msg)
    caught_sync_err[] = true
end
@assert caught_sync_err[]

println("\n[PASS] 示例 06 全部校验通过（显式多任务 + 多任务ODE/磁盘/单位/优化 XML 双向回环 + RemoteBackend /v1/jobs 全状态机）。")
