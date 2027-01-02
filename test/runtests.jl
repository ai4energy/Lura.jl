using Test
using LinearAlgebra
using Sockets
using Lura

@testset "Lura.jl 核心架构与端到端全量测试" begin
    @testset "1. 稳态热平衡 + to_xml + show + 内核元数据" begin
        @test !isempty(engine_version())
        @test abi_version() >= 3
        fls = allowed_fluids()
        @test "water" in fls && "co2" in fls && length(fls) == 6

        m = Model("HeaterBalance"; backend=LocalBackend())
        @parameters m begin
            T_in = 300.0
            dT = 25.0
        end
        @variables m begin
            T_out = 300.0
        end
        @equations m begin
            T_out ~ T_in + dT
        end

        xml = to_xml(m)
        @test occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", xml)
        @test occursin("schema=\"esml/v3\"", xml)
        @test occursin("version=\"3.0.1\"", xml)
        @test occursin("<models>", xml) && occursin("</models>", xml)
        @test occursin("<systems>", xml) && occursin("</systems>", xml)
        @test occursin("<tasks>", xml) && occursin("</tasks>", xml)

        sol = solve!(m; disp=true)
        @test sol.ok
        @test sol.mode == :steady
        @test sol.backend == "local"
        @test isapprox(value(T_out), 325.0; atol=1e-6)

        txt = sprint(show, m)
        @test occursin("HeaterBalance", txt)
        html = sprint(show, MIME"text/html"(), m)
        @test occursin("Lura.Model", html)
        @test occursin("Lura.SolveResult", sprint(show, sol))
    end

    @testset "2. 动态一阶衰减 ODE 与轨迹回填 (D(x) ~ -x / tau)" begin
        m = Model("FirstOrderDecay"; remote=false)
        @parameters m tau = 2.0 unit = "s"
        @variables m x = 1.0
        @equations m D(x) ~ -x / tau

        sol = solve!(m; tspan=(0.0, 4.0), dt=0.1, disp=true)
        @test sol.ok
        @test sol.mode == :simulate
        @test isapprox(value(x), exp(-2.0); atol=1e-2)
        @test length(sol.times) > 10
        @test length(x.trajectory) == length(sol.times)
        @test isapprox(x.trajectory[1], 1.0; atol=1e-6)
        @test isapprox(x.trajectory[end], value(x); atol=1e-12)
        @test haskey(sol.trajectories, "x")
    end

    @testset "3. 非线性优化 (@objective Min) 与残差表" begin
        m = Model("QuadraticOpt"; backend=LocalBackend())
        @variables m begin
            0.0 <= x <= 10.0, start = 1.0
            0.0 <= y <= 10.0, start = 1.0
        end
        @equations m begin
            x + y ~ 4.0
        end
        @objective m Min (x - 1.0)^2 + (y - 3.0)^2

        sol = solve!(LocalBackend(), m; disp=true)
        @test sol.ok
        @test sol.mode == :optimize
        @test isapprox(value(x), 1.0; atol=1e-3)
        @test isapprox(value(y), 3.0; atol=1e-3)

        rt = residuals(m; atol=1e-3)
        @test rt.all_satisfied
        @test rt.max_abs_residual < 1e-3
        @test rt.max_violation < 1e-3
        @test occursin("ResidualTable", sprint(show, rt))
    end

    @testset "4. 后端多重分发与标准 /v1/jobs 远端协议（严格仅认 ESML_SERVER_URL）" begin
        # 严禁非标准环境变量兜底（仅认 ESML_SERVER_URL）
        legacy_env_key = "ESML_SERVER"
        old_esml = get(ENV, "ESML_SERVER_URL", nothing)
        old_legacy = get(ENV, legacy_env_key, nothing)
        try
            delete!(ENV, "ESML_SERVER_URL")
            ENV[legacy_env_key] = "http://legacy.example.invalid"
            @test_throws ErrorException RemoteBackend()
            @test_throws ErrorException Model("RemoteOnly"; remote=true)

            ENV["ESML_SERVER_URL"] = "https://solver.ai4energy.cn"
            rb_env = RemoteBackend()
            @test rb_env.url == "https://solver.ai4energy.cn"
        finally
            old_esml === nothing ? delete!(ENV, "ESML_SERVER_URL") : (ENV["ESML_SERVER_URL"] = old_esml)
            old_legacy === nothing ? delete!(ENV, legacy_env_key) : (ENV[legacy_env_key] = old_legacy)
        end

        @test_throws ErrorException RemoteBackend("ftp://bad-scheme.example")
        @test_throws ArgumentError RemoteBackend("https://solver.example"; timeout=-1.0)
        @test_throws ArgumentError Model("BadTimeout"; remote=false, timeout=0.0)
        @test_throws ArgumentError Model("BadTimeoutInf"; remote=false, timeout=Inf)

        # 离线完整验证 POST /v1/jobs -> GET /v1/jobs/{id} (queued->running->succeeded) -> GET /v1/jobs/{id}/result
        calls = Vector{Tuple{String,String,Vector{Pair{String,String}},Union{Nothing,String}}}()
        poll_count = Ref(0)
        mock_transport = function (method, url, headers, body)
            push!(calls, (method, url, headers, body))
            if method == "POST" && endswith(url, "/v1/jobs")
                return (202, """{"id":"job-42","status":"queued"}""")
            elseif method == "GET" && endswith(url, "/v1/jobs/job-42")
                poll_count[] += 1
                if poll_count[] == 1
                    return (200, """{"id":"job-42","status":"running"}""")
                else
                    return (200, """{"id":"job-42","status":"succeeded"}""")
                end
            elseif method == "GET" && endswith(url, "/v1/jobs/job-42/result")
                return (200, """{"result":{"ok":true,"observables":{"m.y":42.5},"details":{"kind":"steady","task":"lura_steady"}}}""")
            else
                return (404, """{"error":"not found"}""")
            end
        end

        rb = RemoteBackend("https://api.ai4energy.cn/"; api_key="tok-secret-test", timeout=5.0, poll_interval=0.0, transport=mock_transport)
        m = Model("RemoteDispatch"; backend=LocalBackend())
        @variables m y = 0.0
        @equations m y ~ 42.5

        # 通过多重分发直接用 RemoteBackend 求解原本绑定 LocalBackend 的模型
        sol = solve!(rb, m)
        @test sol.ok
        @test isapprox(value(y), 42.5; atol=1e-12)
        @test length(calls) == 4
        @test calls[1][1] == "POST" && calls[1][2] == "https://api.ai4energy.cn/v1/jobs"
        @test any(p -> p.first == "Authorization" && p.second == "Bearer tok-secret-test", calls[1][3])
        @test calls[2][1] == "GET" && calls[2][2] == "https://api.ai4energy.cn/v1/jobs/job-42"
        @test calls[3][1] == "GET" && calls[3][2] == "https://api.ai4energy.cn/v1/jobs/job-42"
        @test calls[4][1] == "GET" && calls[4][2] == "https://api.ai4energy.cn/v1/jobs/job-42/result"

        # 远端作业失败报错（含同步直返 ok=false 与异步 failed）
        fail_transport = (method, url, headers, body) -> begin
            method == "POST" && return (202, """{"job_id":"job-fail","status":"queued"}""")
            return (200, """{"job_id":"job-fail","status":"failed","error":"非线性求解未收敛"}""")
        end
        rb_fail = RemoteBackend("https://api.ai4energy.cn"; timeout=5.0, poll_interval=0.0, transport=fail_transport)
        @test_throws ErrorException solve!(rb_fail, m)

        sync_fail_rb = RemoteBackend("https://api.ai4energy.cn"; timeout=5.0, poll_interval=0.0,
            transport=(meth, u, h, b) -> (200, """{"ok":false,"observables":{},"message":"singular jacobian"}"""))
        @test_throws ErrorException solve!(sync_fail_rb, m)
    end

    @testset "5. 自动单位推导（MPa/kPa/bar/degC/kPag/s/kW/MW）与跨单位 SI 一致性残差" begin
        # 5.1 压力混合单位 MPa + kPa -> bar
        m_p = Model("PressureMix")
        @parameters m_p begin
            p1 = 1.0, unit = "MPa"
            p2 = 500.0, unit = "kPa"
        end
        @variables m_p begin
            0.0 <= p_bar <= 50.0, start = 1.0, unit = "bar"
        end
        @equations m_p p_bar ~ p1 + p2

        sol_p = solve!(m_p)
        @test sol_p.ok
        @test isapprox(value(p_bar), 15.0; atol=1e-6)
        rt_p = residuals(m_p; atol=1e-6)
        @test rt_p.all_satisfied
        @test rt_p.max_abs_residual < 1e-6

        # 5.2 仿射温度与表压单位 degC -> K、kPag -> Pa、MW -> kW
        m_aff = Model("AffineUnits")
        @parameters m_aff begin
            T_c = 25.0, unit = "degC"
            p_g = 100.0, unit = "kPag"
            P_mw = 2.5, unit = "MW"
        end
        @variables m_aff begin
            T_k = 300.0, unit = "K"
            p_abs = 200000.0, unit = "Pa"
            P_kw = 1000.0, unit = "kW"
        end
        @equations m_aff begin
            T_k ~ T_c
            p_abs ~ p_g
            P_kw ~ P_mw
        end

        sol_aff = solve!(m_aff)
        @test sol_aff.ok
        @test isapprox(value(T_k), 298.15; atol=1e-6)
        @test isapprox(value(p_abs), 201325.0; atol=1e-4)
        @test isapprox(value(P_kw), 2500.0; atol=1e-6)
        rt_aff = residuals(m_aff; atol=1e-4)
        @test rt_aff.all_satisfied

        # 5.3 单位别名规范化（°C -> degC, m3 -> m^3）与工程复合单位自定义量纲原生支持（1/s, Hz, kHz, m^3/h, kJ/(kg*K), kJ/s）
        @test Lura.normalize_unit("°C") == "degC"
        @test Lura.normalize_unit("m3") == "m^3"
        @test Lura.infer_esml_type("1/s") == ("Frequency", "1/s")
        @test Lura.infer_esml_type("kJ/s") == ("Power", "kJ/s")
        m_f = Model("FreqCompat")
        @parameters m_f k = 0.5 unit = "1/s"
        @variables m_f y = 1.0 unit = "Hz"
        @equations m_f y ~ k * 4.0
        @test solve!(m_f).ok
        @test isapprox(value(y), 2.0; atol=1e-6)
        @test residuals(m_f; atol=1e-6).all_satisfied
    end

    @testset "6. 热物性物理域护栏 + 符号 props(...) 非线性反算" begin
        # 6.1 6 工质直算（含别名与 Symbol）
        h_w = props("h", "water"; T=373.15, p=101325.0)
        @test h_w > 400e3
        @test isapprox(props(:h, :ammonia; T=350.0, p=101325.0), props("h", "nh3"; T=350.0, p=101325.0); rtol=1e-12)
        @test isapprox(props("h", "methane"; T=350.0, p=101325.0), props("h", "ch4"; T=350.0, p=101325.0); rtol=1e-12)
        @test props("h", "air"; T=300.0, p=101325.0) > 0
        @test props("h", "co2"; T=350.0, p=1e6) > 0
        @test props("h", "r134a"; T=320.0, p=1e6) > 0
        @test props("h", "water"; T=373.15, x=0.5) > 1.5e6

        # 6.2 物理域护栏严格拦截越界输入（防 T<=0、p<=0、x 越界、水三相点以下发散、NaN/Inf）
        @test_throws DomainError props("h", "water"; T=0.0, p=101325.0)
        @test_throws DomainError props("h", "water"; T=-10.0, p=101325.0)
        @test_throws DomainError props("h", "water"; T=350.0, p=0.0)
        @test_throws DomainError props("h", "water"; T=350.0, p=-100.0)
        @test_throws DomainError props("h", "water"; T=200.0, p=101325.0)   # 水三相点以下防发散 (-6e30)
        @test_throws DomainError props("h", "water"; T=270.0, p=101325.0)   # 水三相点 273.16 K 以下
        @test_throws DomainError props("h", "water"; T=373.15, x=-0.01)     # x < 0
        @test_throws DomainError props("h", "water"; T=373.15, x=1.01)      # x > 1
        @test_throws DomainError props("h", "water"; T=700.0, x=0.5)        # 超临界两相干度无意义
        @test_throws DomainError props("h", "water"; T=NaN, p=101325.0)
        @test_throws DomainError props("h", "water"; T=Inf, p=101325.0)
        @test_throws ArgumentError props("h", "unknown_fluid"; T=350.0, p=101325.0)
        @test_throws ArgumentError props("bad_prop", "water"; T=350.0, p=101325.0)
        @test_throws ArgumentError props("h", "water"; T=350.0, p=101325.0, x=0.5)

        # 6.3 符号 props(...) 非线性反算：已知 (h, p[MPa]) 反求蒸汽温度 T[K]
        h_ref = props("h", "water"; T=500.0, p=1.0e6)
        m_inv = Model("SteamTempInverse")
        @parameters m_inv begin
            p_stm = 1.0, unit = "MPa"
            h_tgt = h_ref
        end
        @variables m_inv begin
            T_stm = 460.0, unit = "K"
        end
        @equations m_inv begin
            props("h", "water"; T=T_stm, p=p_stm) ~ h_tgt
        end

        chk_inv = check(m_inv)
        @test chk_inv.ok
        @test chk_inv.dof == 0
        sol_inv = solve!(m_inv)
        @test sol_inv.ok
        @test isapprox(value(T_stm), 500.0; atol=1e-4)
        rt_inv = residuals(m_inv; atol=1e-2)
        @test rt_inv.all_satisfied

        # 6.4 符号两相 props(T, x) 反算干度 x
        h_two = props("h", "water"; T=373.15, x=0.65)
        m_tx = Model("TwoPhaseQualityInverse")
        @parameters m_tx begin
            T_sat = 373.15
            h_mix = h_two
        end
        @variables m_tx x_q = 0.5
        @equations m_tx props("h", "water"; T=T_sat, x=x_q) ~ h_mix
        @test solve!(m_tx).ok
        @test isapprox(value(x_q), 0.65; atol=1e-6)
    end

    @testset "7. check(m) 自由度、规模、初值物理域与未使用变量预检" begin
        # 欠定 + 未使用变量
        m_under = Model("UnderDetermined")
        @variables m_under begin
            x = 1.0
            y = 1.0
            z_unused = 0.0
        end
        @equations m_under x + y ~ 3.0
        rep = check(m_under)
        @test rep.dof == 2
        @test any(w -> occursin("欠定", w), rep.warnings)
        @test any(w -> occursin("z_unused", w), rep.warnings)
        @test occursin("CheckReport", sprint(show, rep))

        # 33 方程稳态模型不被误警（社区版上限为 ≤ 256 变量/方程、≤ 32 优化决策变量）
        m_33 = Model("Steady33NoFalseAlarm"; backend=LocalBackend())
        @variables m_33 v33[1:33] = 1.0
        @equations m_33 begin
            for i in 1:33
                v33[i] ~ Float64(i)
            end
        end
        rep_33 = check(m_33)
        @test rep_33.ok
        @test !rep_33.exceeds_local_limit
        @test !any(w -> occursin("上限", w) || occursin("RemoteBackend", w), rep_33.warnings)
        sol_33 = solve!(m_33)
        @test sol_33.ok
        @test isapprox(value(v33[33]), 33.0; atol=1e-6)

        # 超过本地 256 变量 / 256 方程社区上限预警
        m_big = Model("BigModel257"; backend=LocalBackend())
        @variables m_big v[1:257] = 1.0
        @equations m_big begin
            for i in 1:257
                v[i] ~ Float64(i)
            end
        end
        rep_big = check(m_big)
        @test rep_big.exceeds_local_limit
        @test any(w -> occursin("RemoteBackend", w), rep_big.warnings)

        # 优化决策变量边界：32 决策变量不超限，33 决策变量精准触发超限预警
        m_dec32 = Model("OptDec32"; backend=LocalBackend())
        @variables m_dec32 0.0 <= d32[1:32] <= 10.0, start = 1.0
        @objective m_dec32 Min sum(d32[i]^2 for i in 1:32)
        rep_d32 = check(m_dec32)
        @test rep_d32.ok
        @test !rep_d32.exceeds_local_limit

        m_dec33 = Model("OptDec33"; backend=LocalBackend())
        @variables m_dec33 0.0 <= d33[1:33] <= 10.0, start = 1.0
        @objective m_dec33 Min sum(d33[i]^2 for i in 1:33)
        rep_d33 = check(m_dec33)
        @test rep_d33.exceeds_local_limit
        @test any(w -> occursin("决策变量", w) && occursin("RemoteBackend", w), rep_d33.warnings)

        # 符号 props 初值低于水三相点预警
        m_bad_init = Model("BadPropsInit")
        @parameters m_bad_init p0 = 101325.0
        @variables m_bad_init begin
            T_bad = 200.0
            h_out = 1e6
        end
        @equations m_bad_init begin
            T_bad ~ 350.0
            h_out ~ props("h", "water"; T=T_bad, p=p0)
        end
        rep_bi = check(m_bad_init)
        @test any(w -> occursin("三相点", w), rep_bi.warnings)
    end

    @testset "8. 显式多任务 LuraTask / Lura.Task 与 run_task!（不遮蔽 Base.Task）" begin
        @test Base.Task === Core.Task
        @test Lura.Task === LuraTask

        m = Model("MultiTaskDecay")
        @parameters m tau = 2.0 unit = "s"
        @variables m x = 1.0
        @equations m D(x) ~ -x / tau

        t_short = SimulateTask("sim_short"; tspan=(0.0, 2.0), dt=0.05)
        t_long = Lura.Task("sim_long", :simulate; tspan=(0.0, 6.0), dt=0.05)
        add_task!(m, t_short)
        add_task!(m, t_long)

        esml_multi = to_esml(m)
        @test occursin("task sim_short", esml_multi)
        @test occursin("task sim_long", esml_multi)

        r1 = run_task!(m, "sim_short")
        @test r1.ok && r1.task == "sim_short"
        @test isapprox(value(x), exp(-1.0); atol=1e-2)

        r2 = run_task!(LocalBackend(), m, "sim_long")
        @test r2.ok && r2.task == "sim_long"
        @test isapprox(value(x), exp(-3.0); atol=1e-2)

        @test_throws ErrorException run_task!(m, "nonexistent_task")
    end

    @testset "9. 双向 load_esml / load_xml / run_esml" begin
        m_orig = Model("RoundTripHeat")
        @parameters m_orig begin
            T_in = 310.0, unit = "K"
            dT = 40.0, unit = "deltaK"
        end
        @variables m_orig T_out = 300.0 unit = "K"
        @equations m_orig T_out ~ T_in + dT

        esml_text = to_esml(m_orig)
        xml_text = to_xml(m_orig)

        # ESML-T 往返加载求解
        m_from_esml = load_esml(esml_text)
        @test length(m_from_esml.params) == 2
        @test length(m_from_esml.vars) == 1
        @test solve!(m_from_esml).ok
        @test isapprox(value(m_from_esml.vars[1]), 350.0; atol=1e-6)
        @test residuals(m_from_esml; atol=1e-6).all_satisfied

        # XML 往返加载求解
        m_from_xml = load_xml(xml_text)
        @test solve!(m_from_xml).ok
        @test isapprox(value(m_from_xml.vars[1]), 350.0; atol=1e-6)

        # 纯 XML（无 <?esml-t-canonical?>）加载求解
        pure_xml = """<?xml version="1.0" encoding="UTF-8"?>
        <esml xmlns="https://www.ai4energy.cn/esml/v3" name="PureXml" version="3.0">
          <model name="M">
            <parameter name="a" type="Real" value="7.0"/>
            <variable name="x" type="Real" initial="1.0"/>
            <equation name="e1">x = a * 3.0</equation>
          </model>
          <system name="S"><instance name="m" modelRef="M"/></system>
          <task name="t" kind="steady" system="S"><observable path="m.x"/></task>
        </esml>"""
        m_pure = load_xml(pure_xml)
        @test solve!(m_pure).ok
        @test isapprox(value(m_pure.vars[1]), 21.0; atol=1e-6)

        # 错误命名空间 XML 拒绝
        @test_throws ErrorException load_xml("<esml xmlns=\"http://wrong.example\"><model name=\"M\"/></esml>")

        # run_esml 支持文本与文件路径
        r_inline = run_esml(esml_text)
        @test r_inline.ok
        @test isapprox(r_inline.values["m.T_out [K]"], 350.0; atol=1e-6)

        mktempdir() do dir
            fp = joinpath(dir, "sample.esml")
            write(fp, esml_text)
            r_file = run_esml(fp)
            @test r_file.ok
            @test isapprox(r_file.values["m.T_out [K]"], 350.0; atol=1e-6)
        end
    end

    @testset "10. 宏卫生（函数内调用）、Unicode 变量名、向量 x[1:n]、多数值类型与 sum(xs)" begin
        function build_and_solve_in_func(n::Int; target_sum::Real=10.0)
            m = Model("函数内建模测试")
            @parameters m begin
                α = 1 // 2                # Rational + Unicode
                β = Float32(0.25)         # Float32
                γ = 2                     # Int
            end
            @variables m begin
                0.0 <= x[1:n] <= 10.0, start = 1.0
                η = 0.5                   # Unicode 变量
                ΔT = 10.0                 # Unicode 多字符变量
            end
            @equations m begin
                sum(x) ~ target_sum
                η ~ α + β + 0 * π + (1 // 4) * (ℯ / ℯ)   # Rational + Irrational (π, ℯ)
                ΔT ~ γ * sum(x)
            end
            @objective m Min sum((x[i] - Float64(i))^2 for i in 1:n)
            sol = solve!(m)
            return (m, sol, x, η, ΔT)
        end

        m_fn, sol_fn, x_vec, η_var, ΔT_var = build_and_solve_in_func(4; target_sum=10.0)
        @test sol_fn.ok
        @test length(x_vec) == 4
        @test isapprox.(value(x_vec), [1.0, 2.0, 3.0, 4.0]; atol=1e-2) |> all
        @test isapprox(value(η_var), 1.0; atol=1e-4)
        @test isapprox(value(ΔT_var), 20.0; atol=1e-3)
        @test residuals(m_fn; atol=1e-2).all_satisfied
        @test occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", to_xml(m_fn))

        # 向量广播方程 x .~ target 与空数组 sum
        m_vec = Model("BroadcastEq")
        @parameters m_vec c[1:3] = [2, 4, 6]
        @variables m_vec y[1:3] = 0.0
        @equations m_vec y .~ (1 // 2) .* c .+ Float32(1.0)
        @test solve!(m_vec).ok
        @test all(isapprox.(value.(y), [2.0, 3.0, 4.0]; atol=1e-6))
        @test Lura.emit_esml(sum(LuraVar[])) == "0.0"
    end

    @testset "11. 红/绿/青队联合消项验证（P0/P1 边界防御与优化等式约束）" begin
        # 青队 P0：3 机组经济调度等式约束 P1 + P2 + P3 ~ 12.0 必须严格生效（绝不掉到下界 6.0）
        m_disp = Model("EconDispatch3Unit")
        @parameters m_disp P_load = 12.0
        @variables m_disp begin
            2.0 <= P1 <= 8.0, start = 4.0
            2.0 <= P2 <= 8.0, start = 4.0
            2.0 <= P3 <= 8.0, start = 4.0
        end
        @equations m_disp P1 + P2 + P3 == P_load   # 同时验证 @equations 内 `==` 重写
        @objective m_disp Min (0.5 * P1^2 + 6.0 * P1) + (0.4 * P2^2 + 7.0 * P2) + (0.6 * P3^2 + 5.0 * P3)
        sol_d = solve!(m_disp)
        @test sol_d.ok
        @test isapprox(value(P1) + value(P2) + value(P3), 12.0; atol=1e-2)
        @test isapprox(sol_d[P1], value(P1); atol=1e-12)
        @test isapprox(sol_d["P2"], value(P2); atol=1e-12)
        @test occursin("Lura.SolveResult", sprint(show, MIME"text/html"(), sol_d))

        # 红队 P0-1 & P0-4 & P1-7：lb > ub、NaN/Inf、重复变量名拦截
        m_guard = Model("Guardrails")
        @test_throws ArgumentError Var(m_guard, 5.0; name="bad_bnd", lb=10.0, ub=5.0)
        @test_throws DomainError Var(m_guard, NaN; name="nan_v")
        @test_throws DomainError Var(m_guard, Inf; name="inf_v")
        @test_throws DomainError Param(m_guard, NaN; name="nan_p")
        @test_throws DomainError Var(m_guard, 1.0; name="nan_lb", lb=NaN)
        v1 = Var(m_guard, 1.0; name="dup_x")
        @test_throws ArgumentError Var(m_guard, 2.0; name="dup_x")

        # 红队 P1-1：Base.== 保持布尔语义，v1 in m_guard.vars 正常工作
        @test v1 in m_guard.vars
        @test v1 == v1
        @test (+v1) === v1

        # 红队 P1-3 & P1-5：空模型、无方程模型、非法 dt/tspan 拦截
        @test_throws ErrorException solve!(Model("EmptyModel"))
        @test_throws ErrorException solve!(m_guard)
        m_ode = Model("BadDt")
        @variables m_ode u = 1.0
        @equations m_ode D(u) ~ -u
        @test_throws ArgumentError solve!(m_ode; tspan=(0.0, 1.0), dt=-0.1)
        @test_throws ArgumentError solve!(m_ode; tspan=(2.0, 1.0), dt=0.1)

        # 红队 P0-8 & P2-1 & P2-3：空主机名 URL 拦截、HTML XSS 转义、含空格模型名安全导出
        @test_throws ErrorException RemoteBackend("http://")
        @test_throws ErrorException RemoteBackend("https:///")
        m_xss = Model("My <script>alert(1)</script> Model")
        @variables m_xss z = 1.0
        @equations m_xss z ~ 2.0
        @test solve!(m_xss).ok
        @test isapprox(value(z), 2.0; atol=1e-6)
        html_xss = sprint(show, MIME"text/html"(), m_xss)
        @test !occursin("<script>", html_xss) && occursin("&lt;script&gt;", html_xss)
    end

    @testset "12. 第 2 轮深度加固：零歧义多重分发 / 线性代数原语 / 活跃状态边界 / 全工质三相点 / 宏糖与 LaTeX" begin
        # 12.1 零方法歧义校验
        @test isempty(Test.detect_ambiguities(Lura))

        # 12.2 inv / x^-1 / abs2 / conj / \ / ℯ^x / dot / A * vars / prod
        m_alg = Model("AlgebraicPrimitives")
        vars = VarArray(m_alg, 1:3; name="v", init=1.0)
        @test (vars[1]^-1) isa AbstractLuraNode
        @test inv(vars[1]) isa AbstractLuraNode
        @test abs2(vars[1]) isa AbstractLuraNode
        @test conj(vars[1]) === vars[1]
        @test (2 \ vars[1]) isa AbstractLuraNode
        @test (ℯ^vars[1]) isa AbstractLuraNode
        @test sum(abs2, vars) isa AbstractLuraNode
        @test dot([1.0, 2.0, 3.0], vars) isa AbstractLuraNode
        mv = [1.0 2.0 3.0] * vars
        @test length(mv) == 1 && mv[1] isa AbstractLuraNode
        @test prod(LuraVar[]) == one(LuraVar)
        @test sum(LuraVar[]) == zero(LuraVar)

        # 12.3 缩减空间优化活跃状态变量上界、obj_expr_1 防撞名、带单位目标与前导下划线变量
        m_sb = Model("OptStateVarActiveBound")
        xsb = Var(m_sb, 5.0; name="x", lb=0.0, ub=10.0)
        ysb = Var(m_sb, 2.0; name="y", lb=0.0, ub=3.0)
        Equation!(m_sb, xsb + ysb ~ 10.0)
        Objective!(m_sb, (xsb - 8.0)^2 + (ysb - 8.0)^2; sense=:min)
        @test solve!(m_sb).ok
        @test isapprox(value(xsb), 7.0; atol=1e-2)
        @test isapprox(value(ysb), 3.0; atol=1e-2)

        m_col = Model("ObjNameCollision")
        xc = Var(m_col, 1.0; name="obj_expr_1", lb=0.0, ub=10.0)
        Objective!(m_col, (xc - 3.0)^2; sense=:min)
        @test solve!(m_col).ok && isapprox(value(xc), 3.0; atol=1e-2)

        m_uo = Model("UnitOptObj")
        pu = Var(m_uo, 2.0; name="p", lb=1.0, ub=3.0, unit="MPa")
        Objective!(m_uo, pu; sense=:min)
        @test solve!(m_uo).ok && isapprox(value(pu), 1.0; atol=1e-2)

        m_lu = Model("LeadUnderscoreBound")
        xlu = Var(m_lu, 1.0; name="_x", lb=0.0, ub=10.0)
        Equation!(m_lu, xlu ~ 2.0)
        @test solve!(m_lu).ok && isapprox(value(xlu), 2.0; atol=1e-6)

        # 12.4 全 6 工质三相点以下拦截 & 未知单位 Kelvins 中文诊断
        @test_throws DomainError props("h", "co2"; T=10.0, p=101325.0)
        @test_throws DomainError props("h", "air"; T=10.0, p=101325.0)
        @test_throws DomainError props("h", "r134a"; T=10.0, p=101325.0)
        m_bu = Model("UnknownUnit")
        a_bu = Param(m_bu, 300.0; name="a", unit="Kelvins")
        x_bu = Var(m_bu, 300.0; name="x", unit="Kelvins")
        Equation!(m_bu, x_bu ~ a_bu)
        @test_throws ErrorException solve!(m_bu)

        # 12.5 声明宏（@variable / @constraint / 分号关键字 / 2D 矩阵 / 带名索引 / .== / if / LaTeX）
        m_jp = Model("MacroFull")
        @parameters(m_jp, T0 = 25.0; unit = "degC")
        @variable(m_jp, T1; start = 20.0, unit = "degC")
        ub_v = [10.0, 20.0, 30.0]
        @variables m_jp begin
            0.0 <= z[i=1:3] <= ub_v[i], start = Float64(i)
            G[1:2, 1:2] = 1.0
        end
        @constraint(m_jp, temp_eq, T1 == T0)
        @equations m_jp begin
            z .== [2.0, 4.0, 6.0]
            for r in 1:2, c in 1:2
                if r == c
                    G[r, c] == Float64(r)
                else
                    G[r, c] == 0.0
                end
            end
        end
        sol_jp = solve!(m_jp)
        @test sol_jp.ok
        @test isapprox(value(T1), 25.0; atol=1e-6)
        @test isapprox(value(z), [2.0, 4.0, 6.0]; atol=1e-6)
        @test isapprox(value(G), [1.0 0.0; 0.0 2.0]; atol=1e-6)
        @test occursin("\\begin{aligned}", sprint(show, MIME"text/latex"(), m_jp))
        @test occursin("\\mathrm{degC}", sprint(show, MIME"text/latex"(), sol_jp))

        # 12.6 ODE 多任务 XML 双向回环 & 严格 RFC 8259 JSON 解析器
        mo1 = Model("OdeXmlRT")
        tau = Param(mo1, 2.0; name="tau", unit="s")
        xo = Var(mo1, 1.0; name="x")
        Equation!(mo1, D(xo) ~ -xo / tau)
        add_task!(mo1, SimulateTask("sim2"; tspan=(0.0, 2.0), dt=0.1))
        add_task!(mo1, SimulateTask("sim4"; tspan=(0.0, 4.0), dt=0.1))
        mo2 = load_xml(to_xml(mo1))
        @test isapprox(run_task!(mo2, "sim2").values["x"], exp(-1.0); atol=2e-2)
        @test isapprox(run_task!(mo2, "sim4").values["x"], exp(-2.0); atol=2e-2)

        @test_throws ErrorException Lura._json_parse("+123")
        @test_throws ErrorException Lura._json_parse("--1")
        @test Lura._json_parse("\"\\uD83D\\uDE00\"") == "😀"
    end

    @testset "13. 第 3 轮合流精进：LinearAlgebra 弱依赖扩展 / LuraAxisArray / @add_task & @tasks / @expressions / m[:x] / set_value! / 低谷活跃边界 / 富展示" begin
        # 13.1 零方法歧义（含递归扩展）+ 不遮蔽 Base.Task 与 Base.@task
        @test isempty(Test.detect_ambiguities(Lura; recursive=true))
        @test Task === Base.Task
        @test getfield(Main, Symbol("@task")) === getfield(Base, Symbol("@task"))

        # 13.2 LinearAlgebra 弱依赖包扩展 + 零常量折叠（含带物理单位矩阵乘法防 ESML-U001）
        m_la = Model("LinearAlgebraExtTest")
        @variables m_la P_mw[1:3] = 10.0, unit = "MW"
        M_u = [1.0 0.0 0.0; 0.0 1.0 0.0; 0.0 0.0 1.0]
        @parameters m_la B_mw[1:3] = [12.0, 18.0, 24.0], unit = "MW"
        @equations m_la M_u * P_mw .== B_mw
        @test !startswith(Lura.display_expr(dot([1.0, 2.0, 3.0], P_mw)), "(0.0 +")
        @test (Diagonal([1.0, 2.0, 3.0]) * P_mw)[1] isa AbstractLuraNode
        @test ([1.0, 2.0, 3.0]' * P_mw) isa AbstractLuraNode
        @test (P_mw' * Diagonal([1.0, 2.0, 3.0]) * P_mw) isa AbstractLuraNode
        @test solve!(m_la).ok
        @test isapprox(value(P_mw), [12.0, 18.0, 24.0]; atol=1e-6)

        # 13.3 LuraAxisArray 命名轴容器、2D 切片与字典上下界
        m_ax = Model("NamedAxisMicrogrid")
        devices = [:boiler, :chp, :hp]
        ub_map = Dict(:boiler => 30.0, :chp => 50.0, :hp => 20.0)
        @variables m_ax begin
            0.0 <= Q[devices] <= ub_map, start = 10.0
            M2[[:g1, :g2], 1:2] = 1.0
        end
        @test Q isa LuraAxisArray
        @test axiskeys(Q) == devices
        @test haskey(Q, :chp) && !haskey(Q, :wind)
        @test length(M2[:g1, :]) == 2
        @test M2[:, 1] isa AbstractVector
        @equations m_ax begin
            Q[:boiler] == 15.0
            Q[:chp] == 35.0
            Q[:hp] == 10.0
            M2[:g1, 1] == 11.0
            M2[:g1, 2] == 12.0
            M2[:g2, 1] == 21.0
            M2[:g2, 2] == 22.0
        end
        @test solve!(m_ax).ok
        qv = value(Q)
        @test qv isa LuraAxisArray
        @test isapprox(qv[:chp], 35.0; atol=1e-6)
        @test isapprox(value(M2[:g1, :]), [11.0, 12.0]; atol=1e-6)
        @test occursin("LuraAxisArray", sprint(show, MIME"text/plain"(), Q))
        @test occursin("LuraAxisArray", sprint(show, MIME"text/html"(), Q))

        # 13.4 @expression / @expressions 中间复用表达式（不增加额外求解变量）
        m_ex = Model("ExprReuse")
        @parameters m_ex begin
            U_hx = 800.0
            A_hx = 2.5
            T_c = 300.0
        end
        @variables m_ex T_h = 360.0
        @expressions m_ex begin
            ΔT = T_h - T_c
            Q_hx = U_hx * A_hx * ΔT
        end
        @test length(m_ex.vars) == 1
        @equations m_ex Q_hx == 100000.0
        @test solve!(m_ex).ok
        @test isapprox(value(T_h), 350.0; atol=1e-6)

        # 13.5 @add_task / @tasks 卫生宏 + m[:name] 索引 + set_value!/set_start! 安全参数扫描
        m_tk = Model("TaskMacroAndScan")
        @parameters m_tk tau = 2.0, unit = "s"
        @variables m_tk x = 1.0
        @equations m_tk D(x) == -x / tau
        @tasks m_tk begin
            sim_a : simulate, tspan = (0.0, 2.0), dt = 0.05
            sim_b : simulate, tspan = (0.0, 4.0), dt = 0.05
        end
        @add_task m_tk eq_chk steady
        @test length(m_tk.tasks) == 3
        @test any(w -> occursin("微分项", w), check(m_tk; mode=:steady).warnings)

        r_a = run_task!(m_tk, "sim_a")
        @test r_a.ok && isapprox(value(m_tk[:x]), exp(-1.0); atol=1e-2)
        @test haskey(m_tk, :tau) && haskey(m_tk, "x") && !haskey(m_tk, :missing_var)

        # 轨迹火花线与 CheckReport / ResidualTable HTML 渲染
        sol_a_txt = sprint(show, r_a)
        @test occursin("轨迹:", sol_a_txt)
        @test any(c -> c in "▁▂▃▄▅▆▇█", sol_a_txt)
        @test occursin("Lura.CheckReport", sprint(show, MIME"text/html"(), check(m_tk; mode=:simulate)))
        @test occursin("Lura.ResidualTable", sprint(show, MIME"text/html"(), residuals(m_tk)))
        @test occursin("显式任务", sprint(show, MIME"text/html"(), m_tk))

        # set_value! / set_start! 护栏与零重建参数扫描
        set_value!(m_tk[:tau], 4.0)
        set_start!(m_tk[:x], 2.0)
        @test_throws DomainError set_value!(m_tk[:tau], NaN)
        @test_throws DomainError set_start!(m_tk[:x], Inf)
        r_b = run_task!(m_tk, "sim_b")
        @test r_b.ok && isapprox(value(m_tk[:x]), 2.0 * exp(-1.0); atol=2e-2)

        # 13.6 青队 Round 4 工业低谷调度回归（P_load = 3.0 MW 时被消元状态变量 P[3] 下界 0.5 MW 严格满足）
        m_low = Model("LowLoadDispatch3Unit")
        @parameters m_low P_load = 3.0
        @variables m_low begin
            1.0 <= P1 <= 8.0, start = 1.2
            1.0 <= P2 <= 8.0, start = 1.2
            0.5 <= P3 <= 6.0, start = 0.6
        end
        @equations m_low P1 + P2 + P3 == P_load
        @objective m_low Min (0.5 * P1^2 + 6.0 * P1) + (0.4 * P2^2 + 7.0 * P2) + (0.8 * P3^2 + 9.0 * P3)
        sol_low = solve!(m_low)
        @test sol_low.ok
        @test isapprox(value(P1) + value(P2) + value(P3), 3.0; atol=1e-2)
        @test value(P1) >= 1.0 - 1e-2 && value(P2) >= 1.0 - 1e-2 && value(P3) >= 0.5 - 1e-2

        # 13.7 单位拼写智能建议 & LaTeX 双下标/props 美化
        @test Lura.suggest_unit("Mpa") == "MPa"
        @test Lura.suggest_unit("Kelvins") == "K"
        @test Lura.suggest_unit("kw") == "kW"
        m_ltx = Model("LatexPolish")
        @variables m_ltx begin
            P_g[1:2] = 1.0
            T_s = 500.0
            p_s = 1e6
        end
        @equations m_ltx P_g[1] == props("h", "water"; T=T_s, p=p_s)
        ltx_str = sprint(show, MIME"text/latex"(), m_ltx)
        @test occursin("{P_g}_{1}", ltx_str)
        @test occursin("h_{\\mathrm{water}}", ltx_str)
    end

    @testset "14. 第 4 轮核心加固：带单位优化 XML 无损回环 / 混合多任务隔离 / 求解后物性护栏 / 稀疏条件索引 / value(::AbstractLuraNode) / 严苛单次求值" begin
        # 14.1 自动化检查：零方法歧义 + 零意外遮蔽 Base / Core 导出符号
        @test isempty(Test.detect_ambiguities(Lura; recursive=true))
        base_core_exports = union(Set(names(Base)), Set(names(Core)))
        @test isempty([n for n in names(Lura) if n in base_core_exports && n !== :Lura])

        # 14.2 带单位（MPa & 仿射 degC）状态变量活跃边界优化的 XML 双向无损回环（根治 _lbv_* / _lbz_* 丢弃 Bug）
        m_uopt = Model("UnitOptRoundTrip")
        @variables m_uopt begin
            1.0 <= p1 <= 10.0, start = 5.0, unit = "MPa"
            1.0 <= p2 <= 3.0, start = 2.0, unit = "MPa"
        end
        @parameters m_uopt p_tot = 8.0, unit = "MPa"
        @equations m_uopt p1 + p2 == p_tot
        @objective m_uopt Min (p1 - 7.0)^2 + (p2 - 7.0)^2
        @test solve!(m_uopt).ok
        m_uopt2 = load_xml(to_xml(m_uopt))
        @test length(m_uopt2.params) == 1
        @test m_uopt2[:p1].lb == 1.0 && m_uopt2[:p1].ub == 10.0
        @test m_uopt2[:p2].lb == 1.0 && m_uopt2[:p2].ub == 3.0
        @test solve!(m_uopt2).ok
        @test isapprox(value(m_uopt2[:p1]), value(p1); atol=1e-2)
        @test isapprox(value(m_uopt2[:p2]), value(p2); atol=1e-2)

        m_aff_opt = Model("AffineDegCOptRT")
        @variables m_aff_opt begin
            -10.0 <= T1 <= 100.0, start = 40.0, unit = "degC"
            0.0 <= T2 <= 30.0, start = 15.0, unit = "degC"
        end
        @parameters m_aff_opt begin
            dT_ref = 50.0, unit = "deltaK"
            T_tgt = 90.0, unit = "degC"
        end
        @equations m_aff_opt T1 - T2 == dT_ref
        @objective m_aff_opt Min (T1 - T_tgt)^2
        @test solve!(m_aff_opt).ok
        @test isapprox(value(T1), 80.0; atol=1e-2)
        @test isapprox(value(T2), 30.0; atol=1e-2)
        m_aff_opt2 = load_xml(to_xml(m_aff_opt))
        @test length(m_aff_opt2.params) == 2
        @test solve!(m_aff_opt2).ok
        @test isapprox(value(m_aff_opt2[:T1]), 80.0; atol=1e-2)
        @test isapprox(value(m_aff_opt2[:T2]), 30.0; atol=1e-2)

        # 14.3 混合多任务隔离（同模型挂 SteadyTask + OptimizeTask 时执行 steady 绝不被降级为 con）
        m_mix = Model("MixedSteadyAndOpt")
        @variables m_mix begin
            0.0 <= x <= 10.0, start = 2.0
            0.0 <= y <= 10.0, start = 2.0
        end
        @equations m_mix begin
            x + y == 6.0
            x - y == 2.0
        end
        @objective m_mix Min x^2 + y^2
        @tasks m_mix begin
            st_exact : steady
            opt_min : optimize
        end
        r_st = run_task!(m_mix, "st_exact")
        @test r_st.ok
        @test isapprox(value(x), 4.0; atol=1e-5)
        @test isapprox(value(y), 2.0; atol=1e-5)

        # 14.4 value(::AbstractLuraNode) 多重分发 + 稀疏条件索引推导 F[i=1:3, j=1:3; i != j] + 向量链式 .<=
        m_sp = Model("SparseAndExprValue")
        @variables m_sp begin
            0.0 <= F[i=1:3, j=1:3; i != j] <= 10.0, start = 1.0
            v[1:3] = 2.0
        end
        @test F isa Dict
        @test length(F) == 6 && !haskey(F, (1, 1)) && haskey(F, (1, 2))
        @expressions m_sp begin
            total_flow = sum(values(F))
            scaled[k=1:3] = 2.0 * v[k]
            sp_expr[i=1:3; i != 2] = v[i] + 1.0
        end
        @equations m_sp begin
            for ((i, j), fv) in F
                fv == Float64(i + j)
            end
            v .== [1.0, 2.0, 3.0]
        end
        @constraint(m_sp, vec_band, 0.0 .<= v .<= 10.0)
        @test solve!(m_sp).ok
        @test isapprox(value(total_flow), 24.0; atol=1e-6)
        @test isapprox(value(scaled), [2.0, 4.0, 6.0]; atol=1e-6)
        f_vals = value(F)
        @test f_vals isa Dict && isapprox(f_vals[(1, 3)], 4.0; atol=1e-6)
        @test isapprox(value(sp_expr)[3], 4.0; atol=1e-6)

        # 14.5 2D LuraAxisArray 切片保轴、子集向量索引、2D 富展示
        m_2d = Model("Axis2DSlice")
        @variables m_2d G[[:g1, :g2], [:t1, :t2]] = 1.0
        @test haskey(G, :g1, :t2) && !haskey(G, :g3, :t1)
        col1 = G[:, 1]
        @test col1 isa LuraAxisArray && axiskeys(col1) == [:g1, :g2] && col1[:g2] === G[:g2, :t1]
        sub1 = col1[[:g2, :g1]]
        @test sub1 isa LuraAxisArray && axiskeys(sub1) == [:g2, :g1]
        @test occursin("LuraAxisArray", sprint(show, MIME"text/plain"(), G))
        @test occursin("LuraAxisArray", sprint(show, MIME"text/html"(), G))

        # 14.6 非符号模型表达式在单条循环/推导/双边约束下的严格单次求值
        eval_cnt = Ref(0)
        m_once = Model("SingleEvalStrict")
        get_m() = (eval_cnt[] += 1; m_once)
        @variables get_m() u[i=1:3] = Float64(i)
        @test eval_cnt[] == 1
        @equations get_m() for i in 1:3
            u[i] == Float64(i)
        end
        @test eval_cnt[] == 2
        @constraint(get_m(), 0.0 <= u[1] <= 5.0)
        @test eval_cnt[] == 3
        @test solve!(m_once).ok

        # 14.7 符号 props 求解后物理域复核护栏 & RemoteBackend 快速失败/IPv6 支持 & check(m) 有限性/尺度预检
        @test_throws DomainError props("h", "water"; T=3000.0, p=u[1])
        @test_throws DomainError props("h", "water"; T=u[1], p=200e6)
        m_pguard = Model("PostSolvePropsGuard")
        @variables m_pguard begin
            T_low = 200.0
            h_bad = 1e5
        end
        @equations m_pguard begin
            T_low == 200.0
            h_bad == props("h", "water"; T=T_low, p=101325.0)
        end
        @test_throws Union{DomainError, ErrorException} solve!(m_pguard)

        # RemoteBackend: IPv6 主机、POST 即 failed 与轮询中 ok=false 快速失败
        rb_v6 = RemoteBackend("http://[::1]:8080"; timeout=5.0, poll_interval=0.0,
            transport=(meth, u, h, b) -> (200, """{"status":"failed","error":"queue full"}"""))
        @test rb_v6.url == "http://[::1]:8080"
        @test_throws ErrorException solve!(rb_v6, m_once)

        rb_poll_err = RemoteBackend("https://api.ai4energy.cn"; timeout=5.0, poll_interval=0.0,
            transport=(meth, u, h, b) -> meth == "POST" ? (202, """{"id":"j9","status":"queued"}""") : (200, """{"ok":false,"error":"worker crashed"}"""))
        @test_throws ErrorException solve!(rb_poll_err, m_once)

        # check(m) 拦截非法 tspan/dt、NaN 参数与无量纲量级悬殊预警
        m_chk = Model("CheckHardening")
        @parameters m_chk p_scale = 1.0
        @variables m_chk begin
            v_tiny = 1e-4
            v_huge = 1e6
        end
        @equations m_chk begin
            v_tiny == 1e-4 * p_scale
            v_huge == 1e6 * p_scale
        end
        rep_scale = check(m_chk)
        @test any(w -> occursin("量级跨度悬殊", w), rep_scale.warnings)
        p_scale.val = NaN
        rep_nan = check(m_chk)
        @test !rep_nan.ok && any(e -> occursin("非有限数", e), rep_nan.errors)
        p_scale.val = 1.0
        rep_baddt = check(m_chk; mode=:simulate, tspan=(5.0, 1.0), dt=-0.5)
        @test !rep_baddt.ok && any(e -> occursin("时间区间", e), rep_baddt.errors)

        # 14.8 绿队 Round 4/5 建议全收口：set_bounds!、residuals[:name]、@expression(m, name, expr)、LaTeX 优先级、Markdown 展示
        m_g5 = Model("GreenRound5Polish")
        @variables m_g5 begin
            0.0 <= a <= 10.0, start = 2.0
            0.0 <= b <= 10.0, start = 3.0
        end
        @expression(m_g5, ab_sum, a + b)
        @constraint(m_g5, total_bal, ab_sum == 5.0)
        @constraint(m_g5, diff_bal, a - b == 1.0)
        sol_g5 = solve!(m_g5)
        @test sol_g5.ok && haskey(sol_g5, :a) && isapprox(sol_g5[:a], 3.0; atol=1e-6)
        rt_g5 = residuals(m_g5)
        @test haskey(rt_g5, :total_bal) && rt_g5[:total_bal].satisfied
        @test_throws KeyError rt_g5[:missing_eq]
        @test occursin("Lura.CheckReport", sprint(show, MIME"text/markdown"(), check(m_g5)))
        @test occursin("| 状态 | 名称 |", sprint(show, MIME"text/markdown"(), rt_g5))
        set_bounds!(a; lb=1.0, ub=8.0)
        @test a.lb == 1.0 && a.ub == 8.0
        @test_throws ArgumentError set_bounds!(a; lb=9.0, ub=2.0)
        @test_throws DomainError set_bounds!(a; lb=NaN)
        @test occursin("a \\cdot \\left(a + b\\right)", sprint(show, MIME"text/latex"(), a * (a + b)))
        @test occursin("a - \\left(a + b\\right)", sprint(show, MIME"text/latex"(), a - (a + b)))
    end

    @testset "15. 第 5 轮终极收官：XML 回环物性护栏 / 外部多实例名 / 符号任务名 / 批量 set_bounds! / 3 项链式约束 / 残差越界容错 / ANSI 终端着色" begin
        # 15.1 零方法歧义（跨 Lura + Base + LinearAlgebra 全量检测）
        @test isempty(Test.detect_ambiguities(Lura, Base, LinearAlgebra))

        # 15.2 经 to_xml -> load_xml 加载的模型仍完整继承水/全工质物理域护栏（根治 LuraRawExpr 绕过 -6.17e30）
        m_px = Model("PropsXmlGuard")
        @parameters m_px T_p = 350.0
        @variables m_px h_v = 1e5
        @equations m_px h_v == props("h", "water"; T=T_p, p=101325.0)
        @test solve!(m_px).ok
        m_px2 = load_xml(to_xml(m_px))
        @test solve!(m_px2).ok
        @test isapprox(value(m_px2, m_px2.eqs[1].rhs), value(m_px2[:h_v]); rtol=1e-6)
        set_value!(m_px2[:T_p], 200.0)
        rep_px2 = check(m_px2)
        @test any(w -> occursin("三相点", w) || occursin("物理域", w), rep_px2.warnings)
        @test_throws DomainError solve!(m_px2)

        # 15.3 residuals(m) 对未收敛/越界符号 props 不崩溃，优雅标注越界备注
        rt_bad = residuals(m_px2)
        @test !rt_bad.all_satisfied
        @test !rt_bad[1].satisfied && occursin("越界", rt_bad[1].note)

        # 15.4 外部 ESML-T 自定义实例名（如 plant.T_out）与带括号负边界加载回环
        ext_esml = """
        esml CustomPlant version "3.0"

        model Boiler {
          param T_in : Temperature [K] = 300.0
          param dT : TemperatureDifference [deltaK] = 20.0
          var T_out : Temperature [K] init 310.0
          eq e1 : T_out = (T_in + dT)
        }

        system S {
          inst plant : Boiler
        }

        task steady_plant : steady (system=S) {
          obs plant.T_out [K]
        }
        """
        m_ext = load_esml(ext_esml)
        @test length(m_ext.tasks) == 1 && m_ext.tasks[1].observables == ["T_out"]
        r_ext = run_task!(m_ext, :steady_plant)
        @test r_ext.ok && isapprox(value(m_ext[:T_out]), 320.0; atol=1e-6)
        @test solve!(m_ext; task=:steady_plant).ok
        @test run_esml(ext_esml; task=:steady_plant).ok

        # 15.5 批量 set_bounds!(vs; lb=..., ub=...) 原子校验（失败不留脏状态）
        m_sb = Model("BatchSetBounds")
        @variables m_sb 0.0 <= p[1:3] <= 10.0, start = 2.0
        set_bounds!(p; lb=[1.0, 2.0, 3.0], ub=8.0)
        @test [v.lb for v in p] == [1.0, 2.0, 3.0]
        @test [v.ub for v in p] == [8.0, 8.0, 8.0]
        @test_throws ArgumentError set_bounds!(p; lb=[0.0, 9.0, 0.0])
        @test p[1].lb == 1.0 && p[2].lb == 2.0  # 原子回滚，未被部分改写
        set_bounds!(p; ub=nothing)
        @test all(v -> v.ub === nothing, p)

        # 15.6 任意长度链式比较约束 0.0 <= x <= y <= 10.0（含耦合不等式 x <= y 严防内核误判箱式边界）与一元负号 LaTeX 括号保护
        m_ch = Model("MultiChainAndLatex")
        @variables m_ch begin
            x = 1.0
            y = 4.0
        end
        @constraint(m_ch, order_chain, 0.0 <= x <= y <= 10.0)
        @test length(m_ch.eqs) == 3
        @test [e.name for e in m_ch.eqs] == ["order_chain_1", "order_chain_2", "order_chain_3"]
        @objective m_ch Min (x - 6.0)^2 + (y - 2.0)^2
        @test solve!(m_ch).ok
        @test value(x) >= -1e-3 && value(y) <= 10.0 + 1e-3
        @test value(x) <= value(y) + 1e-3  # 严格满足耦合不等式 x <= y（此前内核误将 x <= y 当作 x <= 4.0 导致 x=4, y=2 严重越界）
        @test residuals(m_ch; atol=1e-3).all_satisfied
        @test occursin("-\\left(x + y\\right)", sprint(show, MIME"text/latex"(), -(x + y)))

        # 15.7 终端 ANSI 柔和着色（:color=>true 含 ANSI 转义；默认无色输出 100% 纯净零转义码）
        plain_m = sprint(show, m_ch)
        color_m = sprint(show, m_ch; context=:color => true)
        @test !occursin("\e[", plain_m) && occursin("\e[", color_m)
        plain_rt = sprint(show, residuals(m_ch))
        color_rt = sprint(show, residuals(m_ch); context=:color => true)
        @test !occursin("\e[", plain_rt) && occursin("\e[", color_rt)
        plain_chk = sprint(show, check(m_ch))
        color_chk = sprint(show, check(m_ch); context=:color => true)
        @test !occursin("\e[", plain_chk) && occursin("\e[", color_chk)

        # 15.8 绿队 Round 5 合流：@parameter / @constraints 具名块 / SolveResult Markdown / suggest_units
        m_g5f = Model("GreenRound5Final")
        p_mw = @parameter(m_g5f, P_mw = 10.0; unit = "MW")
        @test p_mw isa LuraParam && value(p_mw) == 10.0 && p_mw.unit == "MW"
        p_ref = @parameter(m_g5f, P_ref = 10.0)
        @variables m_g5f 0.0 <= q[1:2] <= 10.0, start = 4.0
        @constraints m_g5f begin
            bal_sum, q[1] + q[2] == P_ref
            q[1] >= 2.0
        end
        @objective m_g5f Min (q[1] - 3.0)^2 + (q[2] - 7.0)^2
        sol_g5f = solve!(m_g5f)
        @test sol_g5f.ok && isapprox(value(q[1]), 3.0; atol=1e-2) && isapprox(value(q[2]), 7.0; atol=1e-2)
        @test haskey(residuals(m_g5f), :bal_sum) && residuals(m_g5f)[:bal_sum].satisfied
        md_sol = sprint(show, MIME"text/markdown"(), sol_g5f)
        @test occursin("Lura.SolveResult", md_sol) && occursin("| 变量 | 求解值 | 单位 | 轨迹趋势 |", md_sol)
        @test "MPa" in Lura.suggest_units("Mpa")
    end

    @testset "16. Ai4Energy 标准库统一加载器、双后端路由与跨语言一致性" begin
        oss_env = strip(first(split(get(ENV, "ESML_LIBRARY_PATH", ""), Sys.iswindows() ? ';' : ':')))
        oss_root = oss_env
        if !isempty(oss_root) && isfile(joinpath(oss_root, "catalog.json"))
            # 16.1 检索与加载
            hits = Lura.Library.search("冷水机组"; discipline="hvac", tier="community", root=oss_root)
            @test !isempty(hits)
            @test any(h -> h["component_id"] == "06-buildings-hvac/hvac/electric-eir:ElectricEirChiller", hits)

            comp = Lura.Library.load("06-buildings-hvac/hvac/electric-eir:ElectricEirChiller"; root=oss_root)
            @test comp.document !== nothing
            @test comp.visual !== nothing && comp.visual["icon_key"] == "CoolingCoil"
            @test length(comp.params) >= 3
            @test !isempty(comp.tasks)
            @test check(comp)["ok"] == true

            res = run(comp; task="verify_steady", backend=:auto)
            @test res["ok"] == true && res["backend"] == "local"
            @test isapprox(res["observables"]["chiller.cap_ft"], 1.000136622666169; atol=1e-9)

            @test occursin("model ElectricEirChiller", to_esml(comp))
            @test occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", to_xml(comp))
            @test_throws LibraryError to_esmlx(comp)

            # 16.2 跨语言一致性夹具（steady + simulate；若当前库无 conformance 夹具则校验水处理稳态 + 生物制药动态社区组件）
            cases_file = joinpath(oss_root, "tests", "conformance", "library_cases.json")
            if isfile(cases_file)
                cases_data = Lura._json_parse(read(cases_file, String))
                cases = cases_data["cases"]
                steady_case = first(filter(c -> c["kind"] == "steady", cases))
                sim_case = first(filter(c -> c["kind"] == "simulate", cases))
                for cs in (steady_case, sim_case)
                    cobj = Lura.Library.load(cs["component_id"]; root=oss_root)
                    r = run(cobj; task=cs["task"], backend=:auto)
                    @test r["ok"] == true
                    rtol = Float64(get(cs, "rtol", 1e-9))
                    atol = Float64(get(cs, "atol", 1e-12))
                    for (k, exp_v) in cs["observables"]
                        got_v = Float64(r["observables"][k])
                        @test abs(got_v - Float64(exp_v)) <= max(atol, rtol * abs(Float64(exp_v)))
                    end
                end
            else
                c_ro = Lura.Library.load("08-water-treatment/membranes/ro-membrane-desalination:RoMembraneModule"; root=oss_root)
                r_ro = run(c_ro; task="ro_design_steady", backend=:auto)
                @test r_ro["ok"] == true && r_ro["backend"] == "local"
                @test isapprox(Float64(r_ro["observables"]["ro.recovery"]), 0.450544; atol=1e-4)

                c_sip = Lura.Library.load("11-biopharma/sterilization/sip-thermal-sterilization:SipSterilizationVessel"; root=oss_root)
                r_sip = run(c_sip; task="sip_cycle_35min", backend=:auto)
                @test r_sip["ok"] == true && r_sip["backend"] == "local"
                @test Float64(r_sip["observables"]["vessel.F0_min"]) > 15.0
            end

            # 16.3 运行库 SHA-256 校验 [LURA-LIB-004]
            @test Lura.Library.verify_runtime_sha256() == Lura.Library.DEFAULT_RUNTIME_SHA256
            @test_throws LibraryError run(comp; task="verify_steady", backend=:local, expected_sha256=repeat("0", 64))
        end

        # 16.4 300 变量超规模路由（[LURA-LIB-002] + 自动转远端 + [LURA-LIB-005]）
        lines = String["esml Big300 version \"3.0.1\"", "", "model BigModel {"]
        for i in 1:300
            push!(lines, "  var x$(i) : Real init 1.0")
        end
        for i in 1:300
            push!(lines, "  eq e$(i) : x$(i) = $(Float64(i))")
        end
        append!(lines, ["}", "", "system S {", "  inst m : BigModel", "}", "", "task verify_steady : steady (system=S) {", "  obs m.x1", "}"])
        big_comp = Lura.Library.from_document(join(lines, "\n") * "\n"; component_id="99-test/big:BigModel", model_name="BigModel")

        old_srv = get(ENV, "ESML_SERVER_URL", nothing)
        old_srv2 = get(ENV, "ESML_SERVER", nothing)
        try
            delete!(ENV, "ESML_SERVER_URL")
            delete!(ENV, "ESML_SERVER")
            @test_throws LibraryError run(big_comp; task="verify_steady", backend=:local)
            @test_throws LibraryError run(big_comp; task="verify_steady", backend=:auto)
            @test_throws LibraryError run(big_comp; task="verify_steady", backend=:remote)

            mock_t = (method, url, headers, body) -> begin
                if method == "POST"
                    return (202, """{"job_id":"jl-300","status":"queued"}""")
                elseif endswith(url, "/result")
                    return (200, """{"ok":true,"observables":{"m.x1":1.0}}""")
                else
                    return (200, """{"job_id":"jl-300","status":"succeeded"}""")
                end
            end
            r_rem = run(big_comp; task="verify_steady", backend=:auto, host="https://solve.ai4energy.cn", api_key="tok", transport=mock_t)
            @test r_rem["ok"] == true && r_rem["backend"] == "remote" && r_rem["observables"]["m.x1"] == 1.0

            # 16.5 .esmlx 拒绝本地 [LURA-LIB-003] 并支持远端路由
            mktempdir() do d
                fp = joinpath(d, "enc.esmlx")
                write(fp, UInt8[0x45, 0x53, 0x4d, 0x4c, 0x58])
                enc = Lura.Library.load(fp)
                @test enc.is_encrypted
                @test_throws LibraryError run(enc; backend=:local)
                @test_throws LibraryError run(enc; backend=:auto)
                @test_throws LibraryError check(enc)
                r_enc = run(enc; task="design", backend=:auto, host="https://solve.ai4energy.cn", transport=mock_t)
                @test r_enc["ok"] == true && r_enc["backend"] == "remote"
            end
        finally
            old_srv === nothing ? delete!(ENV, "ESML_SERVER_URL") : (ENV["ESML_SERVER_URL"] = old_srv)
            old_srv2 === nothing ? delete!(ENV, "ESML_SERVER") : (ENV["ESML_SERVER"] = old_srv2)
        end
    end

    @testset "17. Wave 2 红队 P0/P1/P2/P3 全量拔刺回归测试 (W077 + W081)" begin
        # 17.1 LURA-JL-001 & 013: 复合工程单位精确前缀换算与经典传热公式 Q = m*cp*dT（杜绝 1000x/3600x 静默错解）
        m_freq = Model("FreqKHzToHz")
        @parameters m_freq f_in = 1.0, unit = "kHz"
        @variables m_freq f_out = 500.0, unit = "Hz"
        @equations m_freq f_out ~ f_in
        @test check(m_freq).ok
        @test solve!(m_freq).ok
        @test isapprox(value(f_out), 1000.0; atol=1e-6)
        @test residuals(m_freq; atol=1e-6).all_satisfied

        m_vflow = Model("VolFlowConversion")
        @parameters m_vflow V_s = 1.0, unit = "m^3/s"
        @variables m_vflow V_h = 100.0, unit = "m^3/h"
        @equations m_vflow V_h ~ V_s
        @test solve!(m_vflow).ok && isapprox(value(V_h), 3600.0; atol=1e-4)
        @test residuals(m_vflow; atol=1e-6).all_satisfied

        m_cp = Model("SpecificHeatConversion")
        @parameters m_cp cp_kj = 4.186, unit = "kJ/(kg*K)"
        @variables m_cp cp_j = 1000.0, unit = "J/(kg*K)"
        @equations m_cp cp_j ~ cp_kj
        @test solve!(m_cp).ok && isapprox(value(cp_j), 4186.0; atol=1e-4)

        m_heat = Model("HeatFormulaAndKJs")
        @parameters m_heat begin
            m_dot = 2.0, unit = "kg/s"
            cp = 4.186, unit = "kJ/(kg*K)"
            dT = 10.0, unit = "deltaK"
            Q_kjs = 10.0, unit = "kJ/s"
        end
        @variables m_heat begin
            Q = 50.0, unit = "kW"
            Q_kw = 1.0, unit = "kW"
        end
        @equations m_heat begin
            Q ~ m_dot * cp * dT
            Q_kw ~ Q_kjs
        end
        @test solve!(m_heat).ok
        @test isapprox(value(Q), 83.72; atol=1e-4)
        @test isapprox(value(Q_kw), 10.0; atol=1e-6)
        @test residuals(m_heat; atol=1e-3).all_satisfied

        # "C" 不再静默映射 degC，value_si 与 value(expr) 一致
        @test Lura.normalize_unit("C") == "C"
        @test isapprox(value_si(Q), 83720.0; atol=1e-1)

        # 17.2 LURA-JL-002 / 007 / 008 / 017: 宏边界防反噬、卫生隔离、推导式链式/:flatten/嵌套 block 与冲突校验
        # (a) 单边双符号歧义拒绝静默覆盖外层常量；标量边界 + 数组目标 P_min <= P[1:3] 正确解析
        @test_throws LoadError @eval let _m = Model("AmbSymBound"), P_min = 0.0, P_gen = 5.0
            @variables _m P_min <= P_gen
        end
        let _m = Model("SymBoundArr"), P_min = 2.5
            @variables _m P_min <= P[1:3]
            @test length(P) == 3 && all(v -> v.lb == 2.5 && v.ub === nothing, P)
        end

        # (b) 索引变量遮蔽模型名 m + 局部 nothing/String 遮蔽免疫
        let m = Model("ShadowModelName")
            @variables m x[m=1:3] = Float64(m)
            @parameters m p[m=1:3] = Float64(m)
            @test length(x) == 3 && [v.init for v in x] == [1.0, 2.0, 3.0]
            @test length(p) == 3 && [q.val for q in p] == [1.0, 2.0, 3.0]
        end
        let String = Int, nothing = 1, m_hyg = Model("ShadowBuiltins")
            @variables m_hyg x = 2.0
            @add_task m_hyg t1 steady
            @test x.unit === nothing || x.unit === Core.nothing
            @test length(m_hyg.tasks) == 1 && isempty(m_hyg.tasks[1].observables)
        end

        # (c) 推导式链式不等式、双层扁平 :flatten、嵌套 begin..end、冲突声明、@expression 尺寸校验、具名循环去重
        m_comp = Model("CompFlattenBlock")
        @variables m_comp begin
            P[1:2] = 2.0
            Q[1:2] = 2.0
        end
        @equations m_comp begin
            [0.0 <= P[i] <= 10.0 for i in 1:2]
            [P[i] == Q[j] for i in 1:2 for j in 1:2]
            begin
                P[1] == 3.0
                P[2] == 3.0
            end
        end
        @test length(m_comp.eqs) == 10
        @test_throws LoadError @eval let _mc = Model("ConflictBound")
            @variables _mc 0.0 <= x <= 10.0, lb = -5.0
        end
        @test_throws LoadError @eval let _mc2 = Model("ConflictInit")
            @variables _mc2 x = 1.0, start = 2.0
        end
        @test_throws DimensionMismatch let _me = Model("ExprMismatch")
            @variables _me begin x = 1.0; y = 2.0 end
            @expression _me e[1:3] = [x, y]
        end
        m_dupcon = Model("DupNamedConstraint")
        @variables m_dupcon u[1:3] = 1.0
        @constraint m_dupcon bal for i in 1:3
            u[i] == Float64(i)
        end
        @test [e.name for e in m_dupcon.eqs] == ["bal", "bal_2", "bal_3"]
        @test solve!(m_dupcon).ok && residuals(m_dupcon)[:bal_3].satisfied

        # 17.3 LURA-JL-003 & 009: 低压护栏、ODE 中途跌破三相点拦截、两相能力护栏与 Rust 信息零泄露
        @test_throws DomainError props("h", "water"; T=283.16, p=nextfloat(0.0))
        @test_throws DomainError props("rho", "water"; T=283.16, p=1e-300)
        @test_throws DomainError props("rho", "nh3"; T=300.0, p=1e-12)
        @test_throws DomainError props("rho", "r134a"; T=300.0, p=1e-300)
        @test_throws DomainError props("psat", "water"; T=700.0, p=1e5)
        @test_throws DomainError props("tsat", "water"; T=400.0, p=30e6)
        @test_throws DomainError props("cp", "water"; T=373.15, x=0.5)
        @test_throws ArgumentError props("h", "co2"; T=250.0, x=0.5)
        @test_throws ArgumentError props("h", "r134a"; T=300.0, x=0.5)
        @test_throws ArgumentError props("h", "nh3"; T=300.0, x=0.5)

        # ODE 中途跌至 250 K (< 273.16 K 三相点) 后回到 280 K 必须被求解后轨迹复核拦截
        m_dip = Model("OdePropsMidDip")
        @parameters m_dip begin T0 = 280.0, unit="K"; amp = 30.0, unit="deltaK"; tau = 1.0, unit="s" end
        @variables m_dip begin T = 280.0, unit="K"; u = 0.0; v = 1.0; h = 1e5, unit="J/kg" end
        @equations m_dip begin
            D(u) ~ -v / tau
            D(v) ~ u / tau
            T ~ T0 + amp * u
            h ~ props("h", "water"; T=T, p=101325.0)
        end
        @test_throws Union{DomainError, ErrorException} solve!(m_dip; tspan=(0.0, 3.14159), dt=0.1)

        # 脱敏函数严禁残留 crate:: / ref_eos / L4 dispatch
        clean_s = Lura._sanitize_kernel_msg("fluid not supported by backend `ref_eos`: `co2` (during L4 dispatch) See `crate::props::foo()`.")
        @test !occursin("crate::", clean_s) && !occursin("ref_eos", clean_s) && !occursin("L4 dispatch", clean_s)

        # 17.4 LURA-JL-004: install_runtime() 强制 SHA-256 校验拦截篡改文件 & Library 严禁 ESML_SERVER 兜底
        withenv("ESML_SERVER_URL" => nothing, "ESML_SERVER" => "https://legacy-leak.example.com") do
            @test Lura.Library._resolve_remote_url(nothing) === nothing
        end
        mktempdir() do tmp_cache
            # 模拟恶意/损坏镜像：本地 TCP 服务器返回篡改内容（无有效 SHA256SUMS.txt 时回退内置平台固定哈希并拦截）
            port_bad, srv_bad = listenany(ip"127.0.0.1", 0)
            srv_t = @async begin
                try
                    for _ in 1:2
                        sock = accept(srv_bad)
                        try
                            while !isempty(readline(sock)) end
                            body = "NOT_A_VALID_ELF_TAMPERED_BINARY"
                            write(sock, "HTTP/1.1 200 OK\r\nContent-Length: $(ncodeunits(body))\r\nConnection: close\r\n\r\n$(body)")
                            flush(sock)
                        finally
                            close(sock)
                        end
                    end
                catch
                finally
                    close(srv_bad)
                end
            end
            old_lib = Lura._LIB_PATH[]
            try
                @test_throws ErrorException withenv(
                    "http_proxy" => nothing, "https_proxy" => nothing,
                    "HTTP_PROXY" => nothing, "HTTPS_PROXY" => nothing,
                    "all_proxy" => nothing, "ALL_PROXY" => nothing,
                    "NO_PROXY" => "127.0.0.1,localhost",
                ) do
                    Lura.install_runtime(force=true, cache_dir=tmp_cache, mirror_url="http://127.0.0.1:$(port_bad)", tag="nonexistent-tag-w2")
                end
                @test !isfile(joinpath(tmp_cache, Lura.runtime_filename()))
            finally
                Lura._LIB_PATH[] = old_lib
                try close(srv_bad) catch end
                try wait(srv_t) catch end
            end
        end

        # 17.5 LURA-JL-005 / 006 / 015 / 016 / 021: 零底层歧义、sum(; dims)、promote、Matrix*LuraAxisArray、3D 轴容器、isequal/LuraConst、D/clamp
        ext = Base.get_extension(Lura, :LuraLinearAlgebraExt)
        ambs_bottom = Test.detect_ambiguities(Lura, ext, Base, Core, LinearAlgebra; recursive=true, ambiguous_bottom=true)
        lura_ambs_bottom = filter(((m1, m2),) -> any(m -> m.module in (Lura, Lura.Library, ext), (m1, m2)), ambs_bottom)
        @test isempty(lura_ambs_bottom)
        @test Base.promote_op(+, Union{}, LuraVar) === Union{}
        @test Base.promote_op(LinearAlgebra.matprod, Union{}, LuraVar) === Union{}
        @test isempty(Matrix{Union{}}(undef, 0, 0) * Vector{LuraVar}())

        m_alg2 = Model("AlgAndAxis3D")
        @parameters m_alg2 p0 = 1.0
        @variables m_alg2 begin
            x0 = 1.0
            G2[1:2, 1:2] = 1.0
            M2[[:g1, :g2], [:t1, :t2]] = 1.0
            A3[[:a, :b], [:c, :d], [:e, :f]] = 1.0
        end
        @test size(sum(G2; dims=1)) == (1, 2)
        @test size(sum(v -> v^2, G2; dims=2)) == (2, 1)
        @test size([1.0 2.0; 3.0 4.0] * M2) == (2, 2)
        px, pp = promote(x0, p0)
        @test typeof(px) === typeof(pp) && px isa AbstractLuraNode
        @test (x0 == (1 + 2im)) === false
        @test (Lura.LuraConst(1.0) == (1 + 0im)) === true
        @test_throws DomainError Lura.LuraConst(NaN)
        @test isequal(Lura.LuraConst(-0.0), 0.0) === false
        @test A3[:a, :c, :e] isa LuraVar
        @test haskey(A3, :a, :c, :e) && !haskey(A3, :z, :c, :e)
        @test length(Dict(M2)) == 4 && haskey(Dict(M2), (:g1, :t2))
        @test M2[:g1, [:t1, :t2]] isa LuraAxisArray
        @test occursin("LuraAxisArray", sprint(show, MIME"text/html"(), A3))
        @test_throws ArgumentError D(x0 + p0)
        @test clamp(x0, 0.0, 10.0) isa AbstractLuraNode

        # 17.6 LURA-JL-010 / 011 / 019: 远端短超时、/result deadline、timed_out/rejected、缺观测值拒保初值、URL 禁 ?/#、RFC8259 JSON
        @test_throws ErrorException RemoteBackend("https://solver.example.com/api?tenant=a")
        @test_throws ErrorException RemoteBackend("https://solver.example.com/api#frag")
        @test_throws ErrorException Lura._json_parse("\"\\uD800\"")
        @test_throws ErrorException Lura._json_parse("\"\\uDC00\"")
        @test_throws ErrorException Lura._json_parse("\"hello\nworld\"")
        @test_throws ErrorException Lura._json_parse(repeat("[", 150) * repeat("]", 150))

        m_rm = Model("RemoteHardening")
        @variables m_rm x = 123.45
        @equations m_rm x ~ 2.0
        # timed_out 立即报错不空转
        polls_to = Ref(0)
        rb_to = RemoteBackend("https://api.ai4energy.cn"; timeout=5.0, poll_interval=0.0, transport=(meth, u, h, b) -> begin
            meth == "POST" && return (202, """{"id":"job-to","status":"queued"}""")
            polls_to[] += 1
            return (200, """{"id":"job-to","status":"timed_out","error":"server timed out"}""")
        end)
        @test_throws ErrorException solve!(rb_to, m_rm)
        @test polls_to[] == 1

        # 远端返回 {"m.x": null} 或 {} 必须报错，绝不保留初值 123.45 返回 ok=true
        rb_null = RemoteBackend("https://api.ai4energy.cn"; timeout=5.0, poll_interval=0.0,
            transport=(meth, u, h, b) -> (200, """{"ok":true,"observables":{"m.x":null}}"""))
        @test_throws ErrorException solve!(rb_null, m_rm)
        rb_empty = RemoteBackend("https://api.ai4energy.cn"; timeout=5.0, poll_interval=0.0,
            transport=(meth, u, h, b) -> (200, """{"ok":true,"observables":{}}"""))
        @test_throws ErrorException solve!(rb_empty, m_rm)

        # /result 调用前 deadline 检查（轮询耗尽总超时后不再发起 /result）
        result_called = Ref(false)
        rb_dl = RemoteBackend("https://api.ai4energy.cn"; timeout=0.05, poll_interval=0.0, transport=(meth, u, h, b) -> begin
            if meth == "POST"
                return (202, """{"id":"j-dl","status":"queued"}""")
            elseif endswith(u, "/result")
                result_called[] = true
                return (200, """{"ok":true,"observables":{"m.x":2.0}}""")
            else
                sleep(0.08)
                return (200, """{"id":"j-dl","status":"succeeded"}""")
            end
        end)
        @test_throws ErrorException solve!(rb_dl, m_rm)
        @test !result_called[]

        # 真实本地挂起 TCP 服务器验证短超时（timeout=0.2s 不再被 max(1.0, ...) 拉长至 >=1.0s）
        port_hang, srv_hang = listenany(ip"127.0.0.1", 0)
        hang_task = @async begin
            try
                sock = accept(srv_hang)
                sleep(1.5)
                close(sock)
            catch
            finally
                close(srv_hang)
            end
        end
        t_hang0 = time()
        @test_throws ErrorException withenv(
            "http_proxy" => nothing, "https_proxy" => nothing,
            "HTTP_PROXY" => nothing, "HTTPS_PROXY" => nothing,
            "all_proxy" => nothing, "ALL_PROXY" => nothing,
            "NO_PROXY" => "127.0.0.1,localhost",
        ) do
            rb_hang = RemoteBackend("http://127.0.0.1:$(port_hang)"; timeout=0.2, poll_interval=0.05)
            solve!(rb_hang, m_rm)
        end
        t_hang_elapsed = time() - t_hang0
        @test t_hang_elapsed < 0.9
        try close(srv_hang) catch end
        try wait(hang_task) catch end

        # Library 状态机：同步 ok=false、rejected 立即失败不空转、JSON null 不抛 MethodError
        lib_comp = Lura.Library.from_document("esml S version \"3.0\"\nmodel M { var x : Real init 1.0\n eq e1 : x = 2.0 }\nsystem S { inst m : M }\ntask t : steady (system=S) { obs m.x }\n")
        @test_throws LibraryError run(lib_comp; backend=:remote, host="https://solve.ai4energy.cn",
            transport=(meth, u, h, b) -> (200, """{"ok":false,"status":"failed","code":"ESML-K900","message":"license expired"}"""))
        lib_polls = Ref(0)
        @test_throws LibraryError run(lib_comp; backend=:remote, host="https://solve.ai4energy.cn", timeout=1.0,
            transport=(meth, u, h, b) -> begin
                meth == "POST" && return (202, """{"job_id":"j1","status":"queued"}""")
                lib_polls[] += 1
                return (200, """{"job_id":"j1","status":"rejected","error":"bad job"}""")
            end)
        @test lib_polls[] == 1
        @test_throws LibraryError run(lib_comp; backend=:remote, host="https://solve.ai4energy.cn",
            transport=(meth, u, h, b) -> meth == "POST" ? (202, """{"job_id":"j2","status":"queued"}""") : (200, "null"))

        # 17.7 LURA-JL-014 / 018 / 020: Unicode 原名 XML 回环、任务名去重、NFC 索引、_cz_* 还原、LaTeX 多下划线与希腊变体
        m_uni = Model("UnicodeRoundTrip")
        @variables m_uni begin
            ΔT = 10.0
            η = 0.8
            ṁ = 2.5
        end
        @equations m_uni begin
            ΔT == 25.0
            η == 0.85
            ṁ == 3.0
        end
        @test haskey(m_uni, "m\u0307") && m_uni["m\u0307"] === m_uni["\u1e41"]
        add_task!(m_uni, SteadyTask("task-1"))
        add_task!(m_uni, SteadyTask("task_1"))
        esml_u = to_esml(m_uni)
        @test occursin("task task_1 :", esml_u) && occursin("task task_1_2 :", esml_u)
        m_uni2 = load_xml(to_xml(m_uni))
        @test haskey(m_uni2, "ΔT") && haskey(m_uni2, "η") && solve!(m_uni2).ok

        # 带单位耦合不等式 XML 回环零 _cz_* 泄露
        m_cz = Model("UnitCouplingRT")
        @variables m_cz begin
            0.0 <= x <= 10.0, start = 2.0, unit = "MW"
            0.0 <= y <= 10.0, start = 5.0, unit = "MW"
        end
        @equations m_cz x <= y
        @objective m_cz Min (x - 6.0)^2 + (y - 2.0)^2
        @test solve!(m_cz).ok
        m_cz2 = load_xml(to_xml(m_cz))
        @test isempty(m_cz2.params)
        @test length(m_cz2.eqs) == 1 && solve!(m_cz2).ok

        # LaTeX 多下划线防双重下标 & 希腊变体 ϵ/ϕ/ϑ/ϱ
        m_ltx2 = Model("LatexVarsAndVariants")
        @variables m_ltx2 begin
            T_hot_in = 350.0
            P_gen_1[1:2] = 5.0
            ϵ = 1.0
            ϕ = 2.0
        end
        @equations m_ltx2 begin
            ϵ + ϕ == 3.0
            T_hot_in == 350.0
            P_gen_1[1] + P_gen_1[2] == 10.0
        end
        ltx2 = sprint(show, MIME"text/latex"(), m_ltx2)
        @test occursin("\\epsilon", ltx2) && occursin("\\varphi", ltx2)
        @test occursin("T_{\\mathrm{hot\\_in}}", ltx2)
        @test !occursin("T_hot_in", ltx2)
        @test occursin("{P_{\\mathrm{gen\\_1}}}_{1}", ltx2)
    end

    @testset "18. Canonical XSD v3 结构对齐、历史扁平 XML 兼容与 XSD-A1 运行库指纹" begin
        # 18.1 XSD-A1 双平台运行库 SHA-256 指纹校验
        @test Lura.RUNTIME_SHA256_BY_PLATFORM["linux-x86_64"] == "eb6ede4dd6d21df8b22d2b5949350545e5544bca2556f7b3bffb8f356749b3a3"
        @test Lura.RUNTIME_SHA256_BY_PLATFORM["windows-x86_64"] == "2d7c17ab5c12375e679b8f7dde8be2ef0a948c7d123153fe5794e27d84758151"
        @test Lura.Library.verify_runtime_sha256() == Lura.DEFAULT_RUNTIME_SHA256

        function _assert_canonical_xsd_structure(xml::AbstractString; expect_types::Bool=false)
            @test occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", xml)
            @test occursin("schema=\"esml/v3\"", xml)
            @test occursin("version=\"3.0.1\"", xml)
            idx_models = findfirst("<models>", xml)
            idx_systems = findfirst("<systems>", xml)
            idx_tasks = findfirst("<tasks>", xml)
            @test idx_models !== nothing && occursin("</models>", xml)
            @test idx_systems !== nothing && occursin("</systems>", xml)
            @test idx_tasks !== nothing && occursin("</tasks>", xml)
            @test first(idx_models) < first(idx_systems) < first(idx_tasks)
            if expect_types
                idx_types = findfirst("<types>", xml)
                @test idx_types !== nothing && first(idx_types) < first(idx_models)
            end
            @test occursin("<instances>", xml) && occursin("<observables>", xml)
        end

        # 18.2 稳态 / 动态 ODE / 优化三种场景导出 Canonical XML 结构与纯 XML 双向回环
        m_st = Model("CanonSteadyExport")
        @parameters m_st begin
            m_dot = 2.0, unit = "kg/s"
            cp = 4.186, unit = "kJ/(kg*K)"
            dT = 10.0, unit = "deltaK"
        end
        @variables m_st Q = 50.0, unit = "kW"
        @equations m_st Q ~ m_dot * cp * dT
        xml_st = to_xml(m_st)
        _assert_canonical_xsd_structure(xml_st; expect_types=true)
        @test occursin("<parameters>", xml_st) && occursin("<variables>", xml_st) && occursin("<equations>", xml_st)
        xml_st_pure = replace(xml_st, r"<\?esml-t-canonical[\s\S]*?\?>" => "")
        m_st_rt = load_xml(xml_st_pure)
        @test solve!(m_st_rt).ok
        @test isapprox(value(m_st_rt[:Q]), 83.72; atol=1e-4)

        m_dyn = Model("CanonDynamicExport")
        @parameters m_dyn tau = 2.0, unit = "s"
        @variables m_dyn x = 1.0
        @equations m_dyn D(x) ~ -x / tau
        add_task!(m_dyn, SimulateTask("sim_4s"; tspan=(0.0, 4.0), dt=0.1))
        xml_dyn = to_xml(m_dyn)
        _assert_canonical_xsd_structure(xml_dyn)
        @test occursin("<tspan ", xml_dyn)
        xml_dyn_pure = replace(xml_dyn, r"<\?esml-t-canonical[\s\S]*?\?>" => "")
        m_dyn_rt = load_xml(xml_dyn_pure)
        @test length(m_dyn_rt.tasks) == 1 && m_dyn_rt.tasks[1].tspan == (0.0, 4.0)
        r_dyn_rt = run_task!(m_dyn_rt, "sim_4s")
        @test r_dyn_rt.ok && isapprox(value(m_dyn_rt[:x]), exp(-2.0); atol=2e-2)

        m_opt = Model("CanonOptExport")
        @parameters m_opt p_tot = 8.0, unit = "MPa"
        @variables m_opt begin
            1.0 <= p1 <= 10.0, start = 5.0, unit = "MPa"
            1.0 <= p2 <= 3.0, start = 2.0, unit = "MPa"
        end
        @equations m_opt p1 + p2 ~ p_tot
        @objective m_opt Min (p1 - 7.0)^2 + (p2 - 7.0)^2
        xml_opt = to_xml(m_opt)
        _assert_canonical_xsd_structure(xml_opt)
        @test occursin("<constraints>", xml_opt) && occursin("<objectives>", xml_opt) && occursin("<selectObjective ", xml_opt)
        xml_opt_pure = replace(xml_opt, r"<\?esml-t-canonical[\s\S]*?\?>" => "")
        m_opt_rt = load_xml(xml_opt_pure)
        @test solve!(m_opt_rt).ok
        @test isapprox(value(m_opt_rt[:p1]), 5.0; atol=1e-2)
        @test isapprox(value(m_opt_rt[:p2]), 3.0; atol=1e-2)

        # 18.3 纯手写 Canonical XML（含无 type 参数、role="state" 与变量内联 lower/upper 属性）
        canon_opt_xml = """<?xml version="1.0" encoding="UTF-8"?>
        <esml xmlns="https://www.ai4energy.cn/esml/v3" schema="esml/v3" name="HandCanonOpt" version="3.0.1">
          <models>
            <model name="M">
              <parameters>
                <parameter name="c_sum" default="6.0"/>
              </parameters>
              <variables>
                <variable name="x" type="Real" decision="true" lower="1.0" upper="5.0" initial="2.0"/>
                <variable name="y" type="Real" role="state" initial="2.0"/>
              </variables>
              <equations>
                <equation name="e1">y = c_sum - x</equation>
              </equations>
              <objectives>
                <objective name="obj1" sense="min">(x - 4.0)^2 + (y - 2.0)^2</objective>
              </objectives>
            </model>
          </models>
          <systems>
            <system name="S">
              <instances>
                <instance name="m" model="M"/>
              </instances>
            </system>
          </systems>
          <tasks>
            <task name="t_opt" kind="optimize" system="S">
              <selectObjective path="m.obj1"/>
              <observables>
                <observable path="m.x"/>
                <observable path="m.y"/>
              </observables>
            </task>
          </tasks>
        </esml>"""
        m_hco = load_xml(canon_opt_xml)
        @test length(m_hco.params) == 1 && m_hco[:c_sum].val == 6.0
        @test length(m_hco.vars) == 2 && m_hco[:x].lb == 1.0 && m_hco[:x].ub == 5.0 && m_hco[:x].init == 2.0
        @test solve!(m_hco).ok
        @test isapprox(value(m_hco[:x]), 4.0; atol=1e-2)
        @test isapprox(value(m_hco[:y]), 2.0; atol=1e-2)

        # 18.4 历史扁平 XML 兼容测试（稳态 + 动态 ODE + 优化）并可无损升级导出为 Canonical XML
        flat_steady_xml = """<?xml version="1.0" encoding="UTF-8"?>
        <esml xmlns="https://www.ai4energy.cn/esml/v3" name="FlatSteadyCompat" version="3.0">
          <model name="M">
            <parameter name="a" type="Real" value="7.0"/>
            <variable name="x" type="Real" initial="1.0"/>
            <equation name="e1">x = a * 3.0</equation>
          </model>
          <system name="S"><instance name="m" modelRef="M"/></system>
          <task name="t_steady" kind="steady" system="S"><observable path="m.x"/></task>
        </esml>"""
        m_fs = load_xml(flat_steady_xml)
        @test solve!(m_fs).ok && isapprox(value(m_fs[:x]), 21.0; atol=1e-6)
        _assert_canonical_xsd_structure(to_xml(m_fs))

        flat_dyn_xml = """<?xml version="1.0" encoding="UTF-8"?>
        <esml xmlns="https://www.ai4energy.cn/esml/v3" name="FlatDynCompat" version="3.0">
          <model name="M">
            <parameter name="tau" type="Time" unit="s" value="2.0"/>
            <variable name="x" type="Real" initial="1.0"/>
            <equation name="e1">der(x) = -x / tau</equation>
          </model>
          <system name="S"><instance name="m" modelRef="M"/></system>
          <task name="sim_flat" kind="simulate" system="S"><tspan start="0s" end="4s"/><observable path="m.x"/></task>
        </esml>"""
        m_fd = load_xml(flat_dyn_xml)
        @test length(m_fd.tasks) == 1 && m_fd.tasks[1].tspan == (0.0, 4.0)
        r_fd = run_task!(m_fd, "sim_flat")
        @test r_fd.ok && isapprox(value(m_fd[:x]), exp(-2.0); atol=2e-2)
        _assert_canonical_xsd_structure(to_xml(m_fd))

        flat_opt_xml = """<?xml version="1.0" encoding="UTF-8"?>
        <esml xmlns="https://www.ai4energy.cn/esml/v3" name="FlatOptCompat" version="3.0">
          <model name="M">
            <variable name="x" type="Real" decision="true" initial="1.0"/>
            <variable name="y" type="Real" initial="1.0"/>
            <equation name="e1">x + y = 4.0</equation>
            <constraint name="c1">x &gt;= 0.0</constraint>
            <constraint name="c2">x &lt;= 10.0</constraint>
            <objective name="obj1" sense="min">(x - 1.0)^2 + (y - 3.0)^2</objective>
          </model>
          <system name="S"><instance name="m" modelRef="M"/></system>
          <task name="opt_flat" kind="optimize" system="S"><selectObjective path="m.obj1"/><observable path="m.x"/><observable path="m.y"/></task>
        </esml>"""
        m_fo = load_xml(flat_opt_xml)
        @test solve!(m_fo).ok
        @test isapprox(value(m_fo[:x]), 1.0; atol=1e-2)
        @test isapprox(value(m_fo[:y]), 3.0; atol=1e-2)
        _assert_canonical_xsd_structure(to_xml(m_fo))

        # 18.5 若环境提供真 XSD（ESML_CANONICAL_XSD），直接调用 python3 + xmlschema 校验稳态/动态/优化导出 XML
        xsd_env = strip(get(ENV, "ESML_CANONICAL_XSD", ""))
        if !isempty(xsd_env) && isfile(xsd_env)
            py_bin = isfile("/usr/bin/python3") ? "/usr/bin/python3" : Sys.which("python3")
            if py_bin !== nothing
                mktempdir() do d
                    files = String[]
                    for (tag, xdoc) in (("steady", xml_st), ("dynamic", xml_dyn), ("optimize", xml_opt), ("canon_rt", to_xml(m_hco)))
                        fp = joinpath(d, "$(tag).xml")
                        write(fp, xdoc)
                        push!(files, fp)
                    end
                    py_code = "import sys, xmlschema; s = xmlschema.XMLSchema(sys.argv[1]); [s.validate(f) for f in sys.argv[2:]]"
                    @test success(`$py_bin -c $py_code $xsd_env $files`)
                end
            end
        end
    end
end
