# 红队极限对抗测试套件 (Round 5/5 · 终极验收门禁)
# 视角：资深建模工程师与数值分析专家
# 目标：专打多重分发/线性代数、优化约束与缩减空间边界、run_task! 防崩溃与任务名转义、宏边界与 .==、
#       热物性 6 工质域护栏与符号/参数 props 防核爆、单位映射与仿射温压、ESML v3 XML 多任务/纯XML双向回环、
#       /v1/jobs 完整三步异步真实抓包与失败态拦截、JSON RFC8259 与全仓零泄露硬伤

using Test
using LinearAlgebra
using Sockets
using Lura

const REPO_ROOT = normpath(joinpath(@__DIR__, ".."))

function _contains_chinese(s::AbstractString)::Bool
    return occursin(r"[\u4e00-\u9fff]", s)
end

function _capture_error(f)::Tuple{Bool,String,Any}
    try
        f()
        return (false, "", nothing)
    catch e
        return (true, sprint(showerror, e), e)
    end
end

@testset "Lura.jl 红队极限对抗测试 (Round 5 终极门禁)" begin

    # =========================================================================
    # 1. 多重分发与代数边界
    # =========================================================================
    @testset "1. 多重分发与代数边界" begin
        @testset "1.1 多种 Julia 数值类型混合运算 (Int/Float32/Float16/Rational/π/BigFloat/Bool/ℯ/inv)" begin
            m = Model("MixedNumbers"; remote=false)
            x = Var(m, 1.0; name="x")
            # Int + Float32 + Rational(1//2) + π 混合线性方程: (2 + 0.5 + 0.5) * x = 3 * π => x = π
            eq = 2 * x + Float32(0.5) * x + (1 // 2) * x ~ 3 * π
            Equation!(m, eq)
            sol = solve!(m)
            @test sol.ok
            @test isapprox(value(x), Float64(π); atol=1e-5)

            # 右侧与左侧逆序混合、整数幂、有理幂、BigFloat、Float16、UInt8、Int128、BigInt、Bool、ℯ、γ
            m2 = Model("MixedPowers"; remote=false)
            y = Var(m2, 2.0; name="y")
            Equation!(m2, y^2 + BigFloat(0.0) * y + Float16(0.0) * y + UInt8(0) * y + Int128(0) * y + BigInt(0) * y + false * y ~ 9)
            sol2 = solve!(m2)
            @test sol2.ok
            @test isapprox(value(y), 3.0; atol=1e-5)
            @test (ℯ^y) isa Lura.AbstractLuraExpr
            @test (y^(1 // 2)) isa Lura.AbstractLuraExpr
            @test (true * y + Base.MathConstants.γ) isa Lura.AbstractLuraExpr

            # 一元正号 +x（基本代数封闭性）
            @test try
                e_plus = +x
                e_plus isa Lura.AbstractLuraExpr
            catch
                false
            end

            # 字面负幂 x^-1 与 inv(x)（Julia Base.literal_pow 下沉到 inv）
            @test try
                e_inv1 = x^-1
                e_inv2 = inv(x)
                e_inv1 isa Lura.AbstractLuraExpr && e_inv2 isa Lura.AbstractLuraExpr
            catch
                false
            end

            # 常见 Julia 线性代数/优化原语: abs2, conj, adjoint, 左除 2 \ x
            @test try
                abs2(x) isa Lura.AbstractLuraExpr
            catch
                false
            end
            @test try
                conj(x) isa Lura.AbstractLuraExpr
            catch
                false
            end
            @test try
                (2 \ x) isa Lura.AbstractLuraExpr
            catch
                false
            end
        end

        @testset "1.2 sum(vars)/prod(vars)/dot/sum(abs2)/广播/矩阵乘与向量变量宏 x[1:n]" begin
            m = Model("SumVars"; remote=false)
            vars = [Var(m, 1.0; name="v$i") for i in 1:3]
            Equation!(m, sum(vars) ~ 6)
            Equation!(m, vars[1] ~ 1)
            Equation!(m, vars[2] ~ 2)
            sol = solve!(m)
            @test sol.ok
            @test isapprox(value(vars[3]), 3.0; atol=1e-5)

            # 单元素向量与生成器表达式
            @test sum([vars[1]]) isa Lura.AbstractLuraExpr
            @test sum(2 * v for v in vars) isa Lura.AbstractLuraExpr
            # 标量-向量广播与行向量点乘
            @test length(2 .* vars) == 3
            @test length(vars .+ 1) == 3
            @test ([1.0, 2.0, 3.0]' * vars) isa Lura.AbstractLuraExpr

            # Julia 最小二乘惯用法 sum(abs2, vars) 与 LinearAlgebra.dot(c, vars)
            @test try
                sum(abs2, vars) isa Lura.AbstractLuraExpr
            catch
                false
            end
            @test try
                dot([1.0, 2.0, 3.0], vars) isa Lura.AbstractLuraExpr
            catch
                false
            end

            # AbstractLuraExpr 必须实现 Base.Broadcast.broadcastable(x) = Ref(x)
            # 否则 vars .+ vars[1] / vars .~ vars[1] 抛 MethodError: no method matching length(::LuraVar)
            @test try
                r1 = vars .+ vars[1]
                r2 = vars .~ vars[1]
                length(r1) == 3 && length(r2) == 3
            catch
                false
            end

            # 矩阵-向量乘法 A * vars（依赖 Base.zero(::AbstractLuraExpr)）
            @test try
                mv = [1.0 2.0 3.0] * vars
                length(mv) == 1 && mv[1] isa Lura.AbstractLuraExpr
            catch
                false
            end

            # 空变量数组 sum(LuraVar[]) / prod(LuraVar[]) 不应抛 MethodError
            @test try
                z = sum(LuraVar[])
                z isa Lura.AbstractLuraExpr || z == 0
            catch
                false
            end
            @test try
                p = prod(LuraVar[])
                p isa Lura.AbstractLuraExpr || p == 1
            catch
                false
            end

            # 向量变量宏 @variables m v[1:3]（SYNC_BOARD 铁律 #1）
            @test try
                @eval let _mvec = Model("MacroVecVars"; remote=false)
                    @variables _mvec v[1:3] = 1.0
                    length(_mvec.vars) == 3 && length(v) == 3
                end
            catch
                false
            end
        end

        @testset "1.3 Base.== 不得破坏 Julia 标准容器语义 (in / unique / Set)" begin
            m = Model("ContainerSafety"; remote=false)
            x = Var(m, 1.0; name="x")
            y = Var(m, 2.0; name="y")
            @test try
                (x in [x, y]) === true
            catch
                false
            end
            @test try
                length(unique([x, x, y])) == 2
            catch
                false
            end
        end

        @testset "1.4 空方程组与欠定无方程模型" begin
            m_empty = Model("EmptySystem"; remote=false)
            threw_empty, msg_empty, _ = _capture_error(() -> solve!(m_empty))
            @test threw_empty
            @test _contains_chinese(msg_empty)

            m_noeq = Model("NoEquations"; remote=false)
            Var(m_noeq, 1.0; name="x")
            threw_noeq, msg_noeq, _ = _capture_error(() -> solve!(m_noeq))
            @test threw_noeq
            @test _contains_chinese(msg_noeq)

            # run_task! 入口也必须拦截空模型，不得静默返回 ok=true
            threw_rt_empty, msg_rt_empty, _ = _capture_error(() -> run_task!(Model("EmptyTask"; remote=false), SteadyTask("s1")))
            @test threw_rt_empty
            @test _contains_chinese(msg_rt_empty)

            # check(Model("Empty")) 不得返回 ok=true（与 solve! 语义保持一致）
            chk_empty = check(Model("EmptyCheck"; remote=false))
            @test !chk_empty.ok

            # 强制 mode=:optimize 但未设置 Objective! 不得静默返回 ok=true 与未求解初值
            m_noobj = Model("NoObjOpt"; remote=false)
            x_noobj = Var(m_noobj, 1.0; name="x")
            Equation!(m_noobj, x_noobj ~ 2.0)
            threw_noobj, msg_noobj, _ = _capture_error(() -> solve!(m_noobj; mode=:optimize))
            @test threw_noobj
            @test _contains_chinese(msg_noobj)
        end

        @testset "1.5 NaN / Inf 初值、参数、表达式常量与非法 timeout 拦截" begin
            m = Model("NonFiniteGuard"; remote=false)
            for bad in (NaN, Inf, -Inf)
                threw_v, msg_v, _ = _capture_error(() -> Var(m, bad; name="x_bad"))
                @test threw_v
                @test _contains_chinese(msg_v)

                threw_p, msg_p, _ = _capture_error(() -> Param(m, bad; name="p_bad"))
                @test threw_p
                @test _contains_chinese(msg_p)
            end

            # 表达式中混入 NaN / Inf 常量必须在构造期拦截，严禁静默输出 "(x + NaN)"
            x_ok = Var(m, 1.0; name="x_ok")
            for bad in (NaN, Inf, -Inf)
                threw_op, msg_op, _ = _capture_error(() -> x_ok + bad)
                @test threw_op
                @test _contains_chinese(msg_op)
            end

            # 参数扫描中途被写入 NaN/Inf（p.val = NaN / v.init = Inf）时，solve! 必须拦截，严禁静默返回 ok=true, v=0.0
            m_mutnan = Model("MutatedNonFinite"; remote=false)
            p_mut = Param(m_mutnan, 1.0; name="p")
            v_mut = Var(m_mutnan, 1.0; name="v")
            Equation!(m_mutnan, v_mut ~ p_mut)
            p_mut.val = NaN
            threw_pnan, msg_pnan, _ = _capture_error(() -> solve!(m_mutnan))
            @test threw_pnan
            @test _contains_chinese(msg_pnan)

            p_mut.val = 1.0
            v_mut.init = Inf
            threw_vinf, msg_vinf, _ = _capture_error(() -> solve!(m_mutnan))
            @test threw_vinf
            @test _contains_chinese(msg_vinf)

            threw_lb, _, _ = _capture_error(() -> Var(m, 1.0; name="x_nanlb", lb=NaN))
            @test threw_lb
            threw_ub, _, _ = _capture_error(() -> Var(m, 1.0; name="x_nanub", ub=NaN))
            @test threw_ub

            for bad_to in (0.0, -5.0, NaN, Inf)
                threw_to, msg_to, _ = _capture_error(() -> Model("BadTimeout"; remote=false, timeout=bad_to))
                @test threw_to
                @test _contains_chinese(msg_to)
            end

            # LuraTask 必须拒绝 NaN/Inf 的 tspan 与 dt（NaN < 0 为 false、Inf > 0 为 true 的典型陷阱）
            threw_tnan, msg_tnan, _ = _capture_error(() -> LuraTask("bad_ts", :simulate; tspan=(0.0, NaN), dt=0.1))
            @test threw_tnan
            @test _contains_chinese(msg_tnan)
            threw_tinf, msg_tinf, _ = _capture_error(() -> LuraTask("bad_dt", :simulate; tspan=(0.0, 1.0), dt=Inf))
            @test threw_tinf
            @test _contains_chinese(msg_tinf)

            # RemoteBackend 必须拒绝 timeout=Inf 与 poll_interval=Inf
            threw_rb_to, msg_rb_to, _ = _capture_error(() -> RemoteBackend("http://example.com"; timeout=Inf))
            @test threw_rb_to
            @test _contains_chinese(msg_rb_to)
            threw_rb_pi, msg_rb_pi, _ = _capture_error(() -> RemoteBackend("http://example.com"; poll_interval=Inf))
            @test threw_rb_pi
            @test _contains_chinese(msg_rb_pi)
        end

        @testset "1.6 lb > ub 拦截与防 FFI SIGABRT 进程崩溃" begin
            m = Model("BadBounds"; remote=false)
            threw_var, msg_var, _ = _capture_error(() -> Var(m, 7.0; name="x", lb=10.0, ub=5.0))
            @test threw_var
            @test _contains_chinese(msg_var)

            # 宏声明 lb > ub 也必须被拦截
            threw_macro, _, _ = _capture_error(() -> @eval let _mb = Model("BadBoundsMacro"; remote=false)
                @variables _mb 10.0 <= x_bad <= 5.0
            end)
            @test threw_macro

            # 降序写法 10.0 >= x >= 0.0 不得反置为 lb=10.0, ub=0.0
            m_desc = Model("DescBoundsCheck"; remote=false)
            ok_desc = try
                @eval let _md = $m_desc
                    @variables _md 10.0 >= x_desc >= 0.0
                end
                v_d = m_desc.vars[1]
                v_d.lb !== nothing && v_d.ub !== nothing && v_d.lb <= v_d.ub
            catch
                true
            end
            @test ok_desc

            # 隔离验证：即使绕过构造器直接修改 x.lb > x.ub 后调用优化 solve!，
            # 也必须抛出 Julia 异常，严禁触发 libesml_public.so Rust panic (SIGABRT) 炸毁进程
            julia_bin = joinpath(Sys.BINDIR, "julia")
            probe_code = """
            using Lura
            m = Model("SubprocBadBounds"; remote=false)
            x = Var(m, 7.0; name="x")
            x.lb = 10.0
            x.ub = 5.0
            Objective!(m, x^2)
            try
                solve!(m)
                exit(2)
            catch e
                exit(0)
            end
            """
            cmd = Cmd([julia_bin, "--project=$(REPO_ROOT)", "-e", probe_code])
            proc = run(pipeline(ignorestatus(cmd), stdout=devnull, stderr=devnull))
            @test success(proc) && proc.termsignal == 0

            # 隔离验证：通过 run_task! / solve!(m; task=...) 路径也必须拦截 lb > ub，严禁 SIGABRT 炸毁进程
            probe_task_code = """
            using Lura
            m = Model("SubprocTaskBadBounds"; remote=false)
            x = Var(m, 7.0; name="x")
            x.lb = 10.0
            x.ub = 5.0
            Objective!(m, x^2)
            try
                run_task!(m, OptimizeTask("opt1"))
                exit(2)
            catch e
                exit(0)
            end
            """
            cmd_t = Cmd([julia_bin, "--project=$(REPO_ROOT)", "-e", probe_task_code])
            proc_t = run(pipeline(ignorestatus(cmd_t), stdout=devnull, stderr=devnull))
            @test success(proc_t) && proc_t.termsignal == 0
        end

        @testset "1.7 重复变量名 / ODE 步长与轨迹 / 宏卫生 / Unicode 变量 / 参数重求解" begin
            # 重复变量名应拦截
            m_dup = Model("DupVars"; remote=false)
            Var(m_dup, 1.0; name="x")
            threw_dup, _, _ = _capture_error(() -> Var(m_dup, 2.0; name="x"))
            @test threw_dup

            # 函数内宏卫生 esc 测试
            build_fn = function (scale)
                mf = Model("MacroInFunc"; remote=false)
                @parameters mf a = scale
                @variables mf x = 1.0
                @equations mf x ~ 2 * a
                sol_f = solve!(mf)
                return sol_f.ok ? value(x) : NaN
            end
            @test isapprox(build_fn(21.0), 42.0; atol=1e-6)

            # 参数修改后 Re-solve 幂等性
            mr = Model("ResolveCheck"; remote=false)
            ap = Param(mr, 10.0; name="a")
            xr = Var(mr, 1.0; name="x")
            Equation!(mr, xr ~ 2 * ap)
            @test solve!(mr).ok && isapprox(value(xr), 20.0; atol=1e-6)
            ap.val = 25.0
            @test solve!(mr).ok && isapprox(value(xr), 50.0; atol=1e-6)

            # ODE: dt <= 0 与倒置 tspan 应拦截，正常求解后 trajectory 应非空
            m_ode = Model("OdeCheck"; remote=false)
            tau = Param(m_ode, 2.0; name="tau", unit="s")
            x_ode = Var(m_ode, 1.0; name="x")
            Equation!(m_ode, D(x_ode) ~ -x_ode / tau)
            threw_dt, _, _ = _capture_error(() -> solve!(m_ode; tspan=(0.0, 2.0), dt=-0.1))
            @test threw_dt
            threw_ts, _, _ = _capture_error(() -> solve!(m_ode; tspan=(10.0, 0.0), dt=0.1))
            @test threw_ts
            sol_ode = solve!(m_ode; tspan=(0.0, 2.0), dt=0.1)
            @test sol_ode.ok
            @test !isempty(x_ode.trajectory)

            # Unicode 变量 α, η, ΔT、α/alpha 同模型共存、中文变量与下标变量应可端到端求解（SYNC_BOARD 铁律 #1）
            ok_unicode = try
                @eval let _mu = Model("UnicodeModel"; remote=false)
                    @parameters _mu α = 2.0
                    @variables _mu begin
                        η = 1.0
                        alpha = 1.0
                        温度 = 300.0
                        T₁ = 100.0
                    end
                    @equations _mu begin
                        η ~ α * 0.4
                        alpha ~ 5.0
                        温度 ~ 350.0
                        T₁ ~ 温度 - 50.0
                    end
                    _su = solve!(_mu)
                    _su.ok &&
                        isapprox(value(η), 0.8; atol=1e-5) &&
                        isapprox(value(alpha), 5.0; atol=1e-5) &&
                        isapprox(value(温度), 350.0; atol=1e-5) &&
                        isapprox(value(T₁), 300.0; atol=1e-5)
                end
            catch
                false
            end
            @test ok_unicode

            # run_task! 含连字符/中文任务名（to_esml 已清洗，run_task! 必须使用同一清洗后任务名，不得报 task not found）
            ok_task_hyphen = try
                mth = Model("TaskNameSanitize"; remote=false)
                xth = Var(mth, 1.0; name="x")
                Equation!(mth, xth ~ 42.0)
                t_hyph = SteadyTask("task-1")
                t_cn = SteadyTask("设计工况")
                add_task!(mth, t_hyph)
                add_task!(mth, t_cn)
                s_h = run_task!(mth, t_hyph)
                s_c = run_task!(mth, "设计工况")
                s_h.ok && s_c.ok && isapprox(value(xth), 42.0; atol=1e-6)
            catch
                false
            end
            @test ok_task_hyphen

            # @equations 内向量广播 .== 必须正确重写为 .~（避免 :(.==) != Symbol(".==") 导致 BitVector MethodError）
            ok_doteq = try
                @eval let _mde = Model("DotEqMacro"; remote=false)
                    @variables _mde v[1:2] = 1.0
                    @equations _mde v .== [3.0, 4.0]
                    _sde = solve!(_mde)
                    _sde.ok && isapprox(value(v[1]), 3.0; atol=1e-5) && isapprox(value(v[2]), 4.0; atol=1e-5)
                end
            catch
                false
            end
            @test ok_doteq

            # 下划线前缀变量设边界（如 name="_x", lb=0.0）不得拼出双下划线 `_lb__x` 触发 ESML-P005
            ok_lead_under = try
                mlu = Model("LeadUnderscoreBound"; remote=false)
                xu = Var(mlu, 1.0; name="_x", lb=0.0, ub=10.0)
                Equation!(mlu, xu ~ 2.0)
                slu = solve!(mlu)
                slu.ok && isapprox(value(xu), 2.0; atol=1e-6)
            catch
                false
            end
            @test ok_lead_under

            # 宏语法边界：@objective 支持 :max 符号写法、@equations 块内 if 支持 ==、@variables 模型表达式仅求值一次
            ok_obj_sym = try
                @eval let _mo = Model("ObjSymMacro"; remote=false)
                    @variables _mo 0.0 <= x <= 5.0, start = 1.0
                    @objective _mo :max x
                    _so = solve!(_mo)
                    _so.ok && isapprox(value(x), 5.0; atol=1e-2)
                end
            catch
                false
            end
            @test ok_obj_sym

            ok_eq_if = try
                @eval let _mif = Model("EqIfMacro"; remote=false)
                    @variables _mif x = 1.0
                    _flag = true
                    @equations _mif begin
                        if _flag
                            x == 5.0
                        end
                    end
                    _sif = solve!(_mif)
                    _sif.ok && isapprox(value(x), 5.0; atol=1e-6)
                end
            catch
                false
            end
            @test ok_eq_if

            ok_single_eval = try
                @eval let _cnt = Ref(0)
                    _ms = Model("SingleEvalMacro"; remote=false)
                    _getm() = (_cnt[] += 1; _ms)
                    @variables _getm() begin
                        x = 1.0
                        y = 2.0
                    end
                    _cnt[] == 1
                end
            catch
                false
            end
            @test ok_single_eval
        end

        @testset "1.8 优化等式约束生效 / lb==ub 固定变量 / 无界优化 / 非法 sense 与 mode 拦截 / obj_expr_1 防撞名" begin
            # P0: min (x - 8)^2 + (y - 8)^2 s.t. x + y = 10, 0 <= x,y <= 10
            # 解析最优解 (5, 5), obj = 18。若 to_esml 错把等式发成 eq 而非 con，优化器会静默忽略约束跑到 (8, 8)！
            m_opt = Model("ActiveEqOpt"; remote=false)
            x = Var(m_opt, 5.0; name="x", lb=0.0, ub=10.0)
            y = Var(m_opt, 5.0; name="y", lb=0.0, ub=10.0)
            Equation!(m_opt, x + y ~ 10.0)
            Objective!(m_opt, (x - 8.0)^2 + (y - 8.0)^2; sense=:min)
            sol_opt = solve!(m_opt)
            @test sol_opt.ok
            @test isapprox(value(x) + value(y), 10.0; atol=1e-2)
            @test isapprox(value(x), 5.0; atol=1e-1)
            @test isapprox(value(y), 5.0; atol=1e-1)

            # P0: 缩减空间优化中状态变量上的活跃上界不得被静默忽略！
            # min (x - 8)^2 + (y - 8)^2 s.t. x + y = 10, 0 <= x <= 10, 0 <= y <= 3
            # 唯一最优解为 (x=7.0, y=3.0)；若 y 被选为 state var 且忽略 con _ub_y，会静默跑出越界解 y=5.0！
            m_osb = Model("OptStateVarActiveBound"; remote=false)
            xsb = Var(m_osb, 5.0; name="x", lb=0.0, ub=10.0)
            ysb = Var(m_osb, 2.0; name="y", lb=0.0, ub=3.0)
            Equation!(m_osb, xsb + ysb ~ 10.0)
            Objective!(m_osb, (xsb - 8.0)^2 + (ysb - 8.0)^2; sense=:min)
            sol_osb = solve!(m_osb)
            @test sol_osb.ok
            @test value(ysb) <= 3.0 + 1e-2
            @test isapprox(value(xsb), 7.0; atol=1e-1)
            @test isapprox(value(ysb), 3.0; atol=1e-1)

            # 非线性等式约束优化与一般耦合不等式约束优化
            m_nl = Model("OptNonlinearEq"; remote=false)
            xnl = Var(m_nl, 3.0; name="x", lb=0.0, ub=10.0)
            ynl = Var(m_nl, 4.0; name="y", lb=0.0, ub=10.0)
            Equation!(m_nl, xnl^2 + ynl^2 ~ 25.0)
            Objective!(m_nl, xnl + ynl; sense=:max)
            sol_nl = solve!(m_nl)
            @test sol_nl.ok && isapprox(value(xnl), 5.0 / sqrt(2.0); atol=1e-2) && isapprox(value(ynl), 5.0 / sqrt(2.0); atol=1e-2)

            m_iq = Model("OptCoupledIneq"; remote=false)
            xiq = Var(m_iq, 1.0; name="x", lb=0.0, ub=10.0)
            yiq = Var(m_iq, 1.0; name="y", lb=0.0, ub=10.0)
            Equation!(m_iq, xiq + yiq >= 10.0)
            Objective!(m_iq, xiq^2 + yiq^2; sense=:min)
            sol_iq = solve!(m_iq)
            @test sol_iq.ok && isapprox(value(xiq), 5.0; atol=1e-2) && isapprox(value(yiq), 5.0; atol=1e-2)

            # lb == ub 固定变量优化与无上下界优化
            m_fix = Model("FixedBoundOpt"; remote=false)
            xf = Var(m_fix, 5.0; name="x", lb=5.0, ub=5.0)
            Objective!(m_fix, (xf - 1.0)^2; sense=:min)
            sol_fix = solve!(m_fix)
            @test sol_fix.ok && isapprox(value(xf), 5.0; atol=1e-4)

            m_unb = Model("UnboundedOpt"; remote=false)
            xu = Var(m_unb, 0.0; name="x")
            Objective!(m_unb, (xu - 3.0)^2; sense=:min)
            sol_unb = solve!(m_unb)
            @test sol_unb.ok && isapprox(value(xu), 3.0; atol=1e-3)

            # 非法优化方向 sense=:maax 不得静默回退为 :min
            m_sense = Model("BadSense"; remote=false)
            xs = Var(m_sense, 1.0; name="x")
            threw_sense, msg_sense, _ = _capture_error(() -> Objective!(m_sense, xs; sense=:maax))
            @test threw_sense
            @test _contains_chinese(msg_sense)

            # 非法求解模式 mode=:bogus 不得静默回退为 :steady 并伪造 sol.mode == :bogus
            m_mode = Model("BadMode"; remote=false)
            xm = Var(m_mode, 1.0; name="x")
            Equation!(m_mode, xm ~ 2.0)
            threw_mode, msg_mode, _ = _capture_error(() -> solve!(m_mode; mode=:bogus))
            @test threw_mode
            @test _contains_chinese(msg_mode)

            # 用户变量命名为 obj_expr_1 不得与内部目标辅助变量撞名导致错解
            m_col = Model("ObjNameCollision"; remote=false)
            xc = Var(m_col, 1.0; name="obj_expr_1", lb=0.0, ub=10.0)
            Objective!(m_col, (xc - 3.0)^2; sense=:min)
            sol_col = solve!(m_col)
            @test sol_col.ok && isapprox(value(xc), 3.0; atol=1e-2)
        end
    end

    # =========================================================================
    # 2. 物性边界与符号反算
    # =========================================================================
    @testset "2. 物性边界与符号 props 反算" begin
        @testset "2.1 非法温度 T <= 0 清晰中文报错" begin
            for T_bad in (0.0, -10.0, -273.15)
                threw, msg, _ = _capture_error(() -> props("h", "water"; T=T_bad, p=101325.0))
                @test threw
                @test _contains_chinese(msg)
                @test !occursin("fluid not supported", msg)
            end
        end

        @testset "2.2 非法压力 p <= 0 清晰中文报错" begin
            for p_bad in (0.0, -1.0, -101325.0)
                threw, msg, _ = _capture_error(() -> props("h", "water"; T=300.0, p=p_bad))
                @test threw
                @test _contains_chinese(msg)
                @test !occursin("fluid not supported", msg)
            end
        end

        @testset "2.3 非法干度 x = -0.1 / 1.2 清晰中文报错" begin
            for x_bad in (-0.1, 1.2, -1e-6, 1.0001)
                threw, msg, _ = _capture_error(() -> props("h", "water"; T=373.15, x=x_bad))
                @test threw
                @test _contains_chinese(msg)
                @test !occursin("fluid not supported", msg)
            end
        end

        @testset "2.4 三相点以下极低温 (water@200K / co2@10K / air@10K) 与超临界两相拦截" begin
            # 水三相点 (273.16 K) 以下 T = 200 K 不得静默返回 -6.178e30
            threw_tp, msg_tp, _ = _capture_error(() -> props("h", "water"; T=200.0, p=101325.0))
            @test threw_tp
            @test _contains_chinese(msg_tp)

            threw_tx, msg_tx, _ = _capture_error(() -> props("h", "water"; T=200.0, x=0.5))
            @test threw_tx
            @test _contains_chinese(msg_tx)
            @test !occursin("fluid not supported", msg_tx)

            # CO2 三相点 (216.59 K) 以下极低温 T = 10 K 不得静默返回 2.52e11 非物理核爆值（数值与符号两路均须拦截）
            threw_co2, msg_co2, _ = _capture_error(() -> props("h", "co2"; T=10.0, p=101325.0))
            @test threw_co2
            @test _contains_chinese(msg_co2)

            m_sym_co2 = Model("SymCo2Cryo"; remote=false)
            p_sc = Var(m_sym_co2, 101325.0; name="p")
            threw_sym_co2, msg_sym_co2, _ = _capture_error(() -> props("h", "co2"; T=10.0, p=p_sc))
            @test threw_sym_co2
            @test _contains_chinese(msg_sym_co2)

            # 经 Param(200 K) 传入符号 props("h", "water"; T=T, p=p) 求解时，严禁静默返回 -6.178e30 核爆值且 ok=true！
            m_sym_cryo = Model("SymWaterCryoSolve"; remote=false)
            T_cryo = Param(m_sym_cryo, 200.0; name="T")
            p_cryo = Param(m_sym_cryo, 101325.0; name="p")
            h_cryo = Var(m_sym_cryo, 0.0; name="h")
            Equation!(m_sym_cryo, h_cryo ~ props("h", "water"; T=T_cryo, p=p_cryo))
            threw_sym_w, msg_sym_w, _ = _capture_error(() -> solve!(m_sym_cryo))
            @test threw_sym_w
            @test _contains_chinese(msg_sym_w)

            # air / r134a / nh3 / ch4 极低温报错严禁透传 Rust 内部 crate::backend / crate::tuning 路径
            for fl_cryo in ("air", "r134a", "nh3", "ch4")
                threw_fl, msg_fl, _ = _capture_error(() -> props("h", fl_cryo; T=10.0, p=101325.0))
                @test threw_fl
                @test _contains_chinese(msg_fl)
                @test !occursin("crate::", msg_fl)
            end

            # 超临界温度以上（water Tc=647.1 K, co2 Tc=304.1 K）传干度 x 必须给中文诊断，不得透传误导性 fluid not supported
            threw_sc1, msg_sc1, _ = _capture_error(() -> props("h", "water"; T=700.0, x=0.5))
            @test threw_sc1
            @test _contains_chinese(msg_sc1)
            @test !occursin("fluid not supported", msg_sc1)

            threw_sc2, msg_sc2, _ = _capture_error(() -> props("h", "co2"; T=350.0, x=0.5))
            @test threw_sc2
            @test _contains_chinese(msg_sc2)
            @test !occursin("fluid not supported", msg_sc2)
        end

        @testset "2.5 非有限输入、未知工质/物性中文报错、6 工质校验与热力学一致性" begin
            @test_throws Exception props("h", "water"; T=NaN, p=101325.0)
            @test_throws Exception props("h", "water"; T=300.0, p=Inf)
            @test_throws Exception props("h", "water"; T=300.0) # 缺 p/x
            @test_throws Exception props("h", "water"; T=300.0, p=101325.0, x=0.5) # 同时传 p/x

            threw_uf, msg_uf, _ = _capture_error(() -> props("h", "unobtainium"; T=300.0, p=101325.0))
            @test threw_uf && _contains_chinese(msg_uf)
            threw_up, msg_up, _ = _capture_error(() -> props("bogus_prop", "water"; T=300.0, p=101325.0))
            @test threw_up && _contains_chinese(msg_up)

            for fl in ("water", "air", "co2", "r134a", "methane", "ammonia", "ch4", "nh3")
                hv = props("h", fl; T=300.0, p=101325.0)
                @test isfinite(hv) && abs(hv) < 1e9
            end
            # Symbol + Int/Float32/Rational 多重分发直算一致性
            h_ref = props("h", "water"; T=300.0, p=101325.0)
            @test isapprox(props(:h, :water; T=300, p=101325 // 1), h_ref; rtol=1e-12)
            @test isapprox(props("h", "water"; T=Float32(300.0), p=Int32(101325)), h_ref; rtol=1e-6)

            # 热力学一致性校验：水常压饱和区线性杠杆规则与相密度序
            h_l = props("h", "water"; T=373.15, x=0.0)
            h_v = props("h", "water"; T=373.15, x=1.0)
            h_m = props("h", "water"; T=373.15, x=0.5)
            @test h_v > h_l
            @test isapprox(h_m, 0.5 * (h_l + h_v); rtol=1e-6)
            @test props("rho", "water"; T=373.15, x=0.0) > props("rho", "water"; T=373.15, x=1.0)
        end

        @testset "2.6 符号 props 反算（tp 反求 T / tx 反求饱和 T / tp 反求 p / 双状态点焓差）" begin
            # (a) 已知水在 1 atm (101325 Pa) 下 h = 419000 J/kg，反求 T ≈ 373.12 K
            ok_inv_t = try
                m = Model("PropsInversionT"; remote=false)
                p = Param(m, 101325.0; name="p")
                h_target = Param(m, 419000.0; name="h_target")
                T = Var(m, 350.0; name="T")
                h_expr = props("h", "water"; T=T, p=p)
                Equation!(m, h_expr ~ h_target)
                sol = solve!(m)
                sol.ok && isapprox(value(T), 373.123; atol=0.5)
            catch
                false
            end
            @test ok_inv_t

            # (b) 已知两相水 x = 0.5, h = 1.5e6 J/kg，符号 props.tx 反求饱和温度 T ≈ 356.91 K
            ok_inv_tx = try
                m = Model("PropsInversionTX"; remote=false)
                h_target = Param(m, 1.5e6; name="h_target")
                T = Var(m, 370.0; name="T")
                h_expr = props("h", "water"; T=T, x=0.5)
                Equation!(m, h_expr ~ h_target)
                sol = solve!(m)
                sol.ok && isapprox(value(T), 356.91; atol=1.0)
            catch
                false
            end
            @test ok_inv_tx

            # (c) 已知水 T = 373.15 K, h = 419000 J/kg，符号 props.tp 反求压力 p ≈ 101422 Pa
            ok_inv_p = try
                m = Model("PropsInversionP"; remote=false)
                T = Param(m, 373.15; name="T")
                h_target = Param(m, 419000.0; name="h_target")
                p = Var(m, 100000.0; name="p")
                h_expr = props("h", "water"; T=T, p=p)
                Equation!(m, h_expr ~ h_target)
                sol = solve!(m)
                sol.ok && isapprox(value(p), 101422.0; atol=500.0)
            catch
                false
            end
            @test ok_inv_p

            # (d) 复合双状态点焓差方程：props(h, water; T=T2, p) - props(h, water; T=300K, p) = 100 kJ/kg => T2 ≈ 323.93 K
            ok_inv_dh = try
                m = Model("PropsInversionDH"; remote=false)
                p = Param(m, 101325.0; name="p")
                T1 = Param(m, 300.0; name="T1")
                dh = Param(m, 100000.0; name="dh")
                T2 = Var(m, 330.0; name="T2")
                Equation!(m, props("h", "water"; T=T2, p=p) - props("h", "water"; T=T1, p=p) ~ dh)
                sol = solve!(m)
                sol.ok && isapprox(value(T2), 323.928; atol=0.5)
            catch
                false
            end
            @test ok_inv_dh

            # (e) 带物理单位（degC / MPa / kJ/kg）的符号 props 反算
            ok_inv_units = try
                m = Model("PropsInversionUnits"; remote=false)
                p = Param(m, 0.101325; name="p", unit="MPa")
                ht = Param(m, 419.0; name="ht", unit="kJ/kg")
                T = Var(m, 80.0; name="T", unit="degC")
                Equation!(m, props("h", "water"; T=T, p=p) ~ ht)
                sol = solve!(m)
                sol.ok && isapprox(value(T), 99.973; atol=0.5)
            catch
                false
            end
            @test ok_inv_units
        end
    end

    # =========================================================================
    # 3. 单位换算、带单位边界/优化目标与仿射温度防错（ESML 物理量纲视角）
    # =========================================================================
    @testset "3. 单位与仿射温度" begin
        @testset "3.1 MPa-kPa / kJ/kg / kg/s / m^3 / kg/m^3 自动换算与带单位边界优化" begin
            m = Model("UnitMPaKPa"; remote=false)
            p1 = Param(m, 1.0; name="p1", unit="MPa")
            p2 = Param(m, 500.0; name="p2", unit="kPa")
            p_tot = Var(m, 123.0; name="p_tot", unit="kPa")
            Equation!(m, p_tot ~ p1 + p2)
            sol = solve!(m)
            @test sol.ok
            # 1.0 MPa + 500.0 kPa = 1500.0 kPa（不能停留在初值 123.0！），且 residuals(m) 按 SI 一致性满足
            @test isapprox(value(p_tot), 1500.0; atol=1e-6)
            @test haskey(sol.values, "p_tot")
            @test isapprox(get(sol.values, "p_tot", NaN), 1500.0; atol=1e-6)
            rt_u = residuals(m)
            @test rt_u.all_satisfied && rt_u.max_abs_residual < 1e-6

            # bar -> kPa 与 Unicode 温度别名 °C / ℃ / deltaK 自动换算
            ok_bar_c = try
                mbc = Model("UnitBarAndUnicodeC"; remote=false)
                pb = Param(mbc, 1.5; name="pb", unit="bar")
                pk = Var(mbc, 10.0; name="pk", unit="kPa")
                Tc = Param(mbc, 25.0; name="Tc", unit="°C")
                dT = Param(mbc, 15.0; name="dT", unit="deltaK")
                Tk = Var(mbc, 300.0; name="Tk", unit="K")
                Equation!(mbc, pk ~ pb)
                Equation!(mbc, Tk ~ Tc + dT)
                sbc = solve!(mbc)
                sbc.ok && isapprox(value(pk), 150.0; atol=1e-5) && isapprox(value(Tk), 313.15; atol=1e-4)
            catch
                false
            end
            @test ok_bar_c

            # 常用热工比焓单位 kJ/kg -> J/kg
            ok_kj = try
                mh = Model("UnitKJkg"; remote=false)
                h1 = Param(mh, 100.0; name="h1", unit="kJ/kg")
                h2 = Var(mh, 0.0; name="h2", unit="J/kg")
                Equation!(mh, h2 ~ h1)
                sh = solve!(mh)
                sh.ok && isapprox(value(h2), 100000.0; atol=1e-3)
            catch
                false
            end
            @test ok_kj

            # _UNIT_TYPE_MAP 真实内核兼容性：kg/s (MassFlow)、m^3 (Volume)、kg/m^3 (Density) 不得报 ESML-T001 / ESML-U005
            for (u_tag, u_str) in (("MassFlow", "kg/s"), ("Volume", "m^3"), ("Density", "kg/m^3"))
                ok_u = try
                    mu = Model("Unit$(u_tag)"; remote=false)
                    pa = Param(mu, 2.5; name="a", unit=u_str)
                    vx = Var(mu, 1.0; name="x", unit=u_str)
                    Equation!(mu, vx ~ pa)
                    su = solve!(mu)
                    su.ok && isapprox(value(vx), 2.5; atol=1e-5)
                catch
                    false
                end
                @test ok_u
            end

            # 带物理单位的变量设 lb/ub 上下界不得生成无量纲 `p >= 1.0` 触发 ESML-U001
            ok_ubounds = try
                mub = Model("UnitVarBounds"; remote=false)
                p = Var(mub, 1.5; name="p", lb=1.0, ub=2.0, unit="MPa")
                p_ref = Param(mub, 1.5; name="p_ref", unit="MPa")
                Equation!(mub, p ~ p_ref)
                sub = solve!(mub)
                sub.ok && isapprox(value(p), 1.5; atol=1e-5)
            catch
                false
            end
            @test ok_ubounds

            # 带物理单位的优化目标 min p (p in [1.0, 3.0] MPa) 不得因 obj_expr_1 : Real 触发 ESML-U001
            ok_uopt = try
                muo = Model("UnitOptObj"; remote=false)
                p = Var(muo, 2.0; name="p", lb=1.0, ub=3.0, unit="MPa")
                Objective!(muo, p; sense=:min)
                suo = solve!(muo)
                suo.ok && isapprox(value(p), 1.0; atol=1e-2)
            catch
                false
            end
            @test ok_uopt
        end

        @testset "3.2 degC 仿射温度换算、绝对温差叠加与非法相加/标量乘防错" begin
            # 合法转换：25 degC -> 298.15 K 与 0 degC -> 273.15 K
            ok_c2k = try
                m = Model("DegCToK"; remote=false)
                T_c = Param(m, 25.0; name="T_c", unit="degC")
                T_k = Var(m, 300.0; name="T_k", unit="K")
                Equation!(m, T_k ~ T_c)
                sol = solve!(m)
                sol.ok && isapprox(value(T_k), 298.15; atol=1e-4)
            catch
                false
            end
            @test ok_c2k

            # 合法仿射点 + 相对温差：25 degC + 10 K = 35 degC
            ok_c_plus_k = try
                m = Model("DegCPlusK"; remote=false)
                T0 = Param(m, 25.0; name="T0", unit="degC")
                dT = Param(m, 10.0; name="dT", unit="K")
                T_out = Var(m, 30.0; name="T_out", unit="degC")
                Equation!(m, T_out ~ T0 + dT)
                sol = solve!(m)
                sol.ok && isapprox(value(T_out), 35.0; atol=1e-4)
            catch
                false
            end
            @test ok_c_plus_k

            # 合法温差：100 degC - 25 degC = 75 K
            ok_diff = try
                m = Model("DegCDiff"; remote=false)
                T1 = Param(m, 100.0; name="T1", unit="degC")
                T2 = Param(m, 25.0; name="T2", unit="degC")
                dT = Var(m, 50.0; name="dT", unit="K")
                Equation!(m, dT ~ T1 - T2)
                sol = solve!(m)
                sol.ok && isapprox(value(dT), 75.0; atol=1e-4)
            catch
                false
            end
            @test ok_diff

            # 非法仿射相加：25 degC + 30 degC 必须报仿射温度错（而非 Real 类型错）
            m_aff = Model("DegCAddIllegal"; remote=false)
            T1 = Param(m_aff, 25.0; name="T1", unit="degC")
            T2 = Param(m_aff, 30.0; name="T2", unit="degC")
            Ts = Var(m_aff, 50.0; name="Ts", unit="degC")
            Equation!(m_aff, Ts ~ T1 + T2)
            threw_aff, msg_aff, _ = _capture_error(() -> solve!(m_aff))
            @test threw_aff
            @test occursin("ESML-U002", msg_aff) || occursin("仿射", msg_aff) || occursin("affine", lowercase(msg_aff))
            @test !occursin("does not match type 'Real'", msg_aff)

            # 非法仿射标量乘法：2.0 * (25 degC) 也必须报仿射运算错
            m_mul = Model("DegCMulIllegal"; remote=false)
            Tm = Param(m_mul, 25.0; name="Tm", unit="degC")
            Tout = Var(m_mul, 50.0; name="Tout", unit="degC")
            Equation!(m_mul, Tout ~ 2.0 * Tm)
            threw_mul, msg_mul, _ = _capture_error(() -> solve!(m_mul))
            @test threw_mul
            @test occursin("ESML-U002", msg_mul) || occursin("仿射", msg_mul) || occursin("affine", lowercase(msg_mul))
            @test !occursin("does not match type 'Real'", msg_mul)

            # degC 带上下界变量 + 表压仿射单位 kPag 换算与防相加
            ok_degc_bounds = try
                mdb = Model("DegCBounds"; remote=false)
                Tb = Var(mdb, 25.0; name="T", lb=0.0, ub=100.0, unit="degC")
                Tref = Param(mdb, 50.0; name="Tref", unit="degC")
                Equation!(mdb, Tb ~ Tref)
                sdb = solve!(mdb)
                sdb.ok && isapprox(value(Tb), 50.0; atol=1e-4)
            catch
                false
            end
            @test ok_degc_bounds

            ok_kpag = try
                mkg = Model("KPagToKPa"; remote=false)
                pg = Param(mkg, 100.0; name="pg", unit="kPag")
                pa = Var(mkg, 100.0; name="pa", unit="kPa")
                Equation!(mkg, pa ~ pg)
                skg = solve!(mkg)
                skg.ok && isapprox(value(pa), 201.325; atol=1e-3)
            catch
                false
            end
            @test ok_kpag

            m_kpag_add = Model("KPagAddIllegal"; remote=false)
            pg1 = Param(m_kpag_add, 100.0; name="p1", unit="kPag")
            pg2 = Param(m_kpag_add, 100.0; name="p2", unit="kPag")
            pgs = Var(m_kpag_add, 200.0; name="ps", unit="kPag")
            Equation!(m_kpag_add, pgs ~ pg1 + pg2)
            threw_kpa, msg_kpa, _ = _capture_error(() -> solve!(m_kpag_add))
            @test threw_kpa
            @test occursin("ESML-U002", msg_kpa) || occursin("仿射", msg_kpa)
        end

        @testset "3.3 非法量纲与未知单位中文诊断 (K + Pa / Kelvins)" begin
            m = Model("IllegalDim"; remote=false)
            T = Param(m, 300.0; name="T", unit="K")
            P = Param(m, 101325.0; name="P", unit="Pa")
            y = Var(m, 1.0; name="y", unit="K")
            Equation!(m, y ~ T + P)
            threw, msg, _ = _capture_error(() -> solve!(m))
            @test threw
            @test _contains_chinese(msg)
            @test occursin("量纲", msg) || occursin("单位", msg)

            # 未知/拼错单位应有清晰中文诊断
            m_badu = Model("UnknownUnit"; remote=false)
            a_bu = Param(m_badu, 300.0; name="a", unit="Kelvins")
            x_bu = Var(m_badu, 300.0; name="x", unit="Kelvins")
            Equation!(m_badu, x_bu ~ a_bu)
            threw_bu, msg_bu, _ = _capture_error(() -> solve!(m_badu))
            @test threw_bu
            @test _contains_chinese(msg_bu)
        end

        @testset "3.4 @variables 宏支持 unit 属性" begin
            ok_vunit = try
                @eval let _mvu = Model("MacroVarUnit"; remote=false)
                    @variables _mvu begin
                        T_out = 300.0, unit = "K"
                    end
                    _mvu.vars[1].unit == "K"
                end
            catch
                false
            end
            @test ok_vunit
        end
    end

    # =========================================================================
    # 4. 协议合规、XML 双向回环、远端实测与零泄露审计
    # =========================================================================
    @testset "4. 协议合规与零泄露" begin
        @testset "4.1 to_xml 严格命名空间、结构与约束标签 XML 转义" begin
            m = Model("XmlProto"; remote=false)
            @parameters m a = 12.5
            @variables m 0.0 <= x <= 50.0, start = 1.0
            @equations m x ~ 2 * a
            xml = to_xml(m)
            @test occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", xml)
            @test occursin("<?xml", xml)
            @test occursin("<model", xml)
            @test occursin("<equation", xml)
            @test occursin("&lt;=", xml) && occursin("&gt;=", xml)
        end

        @testset "4.2 load_xml 双向回环（稳态 + 动态 ODE）与非法 XML 容错" begin
            @test isdefined(Lura, :load_xml)
            ok_roundtrip = try
                m1 = Model("RoundTrip"; remote=false)
                @parameters m1 a = 10.0
                @variables m1 x = 1.0
                @equations m1 x ~ a + 5.0
                xml1 = to_xml(m1)
                m2 = Lura.load_xml(xml1)
                sol2 = solve!(m2)
                xml2 = to_xml(m2)
                sol2.ok &&
                    isapprox(sol2.values["x"], 15.0; atol=1e-6) &&
                    occursin("xmlns=\"https://www.ai4energy.cn/esml/v3\"", xml2)
            catch
                false
            end
            @test ok_roundtrip

            # 动态 ODE 模型 XML 双向回环（不覆写 tspan，严查 load_xml 不得静默丢弃 tspan 0.0s .. 4.0s！）
            ok_ode_rt = try
                mo1 = Model("OdeRoundTrip"; remote=false)
                tau = Param(mo1, 2.0; name="tau", unit="s")
                xo = Var(mo1, 1.0; name="x")
                Equation!(mo1, D(xo) ~ -xo / tau)
                add_task!(mo1, SimulateTask("sim2"; tspan=(0.0, 2.0), dt=0.1))
                add_task!(mo1, SimulateTask("sim4"; tspan=(0.0, 4.0), dt=0.1))
                xml_o = to_xml(mo1)
                mo2 = Lura.load_xml(xml_o)
                s2_a = run_task!(mo2, "sim2")
                s2_b = run_task!(mo2, "sim4")
                s2_a.ok && s2_b.ok &&
                    isapprox(s2_a.values["x"], exp(-1.0); atol=2e-2) &&
                    isapprox(s2_b.values["x"], exp(-2.0); atol=2e-2)
            catch
                false
            end
            @test ok_ode_rt

            # 纯 XML（移除 <?esml-t-canonical?> 处理指令）、优化模型与带单位/物性模型双向回环
            ok_pure_xml = try
                mp1 = Model("PureXmlRT"; remote=false)
                a = Param(mp1, -5.5; name="a")
                x = Var(mp1, -1.0; name="x")
                Equation!(mp1, x ~ a * 2.0)
                xml_pure = replace(to_xml(mp1), r"<\?esml-t-canonical[\s\S]*?\?>" => "")
                mp2 = Lura.load_xml(xml_pure)
                sp2 = solve!(mp2)
                sp2.ok && isapprox(sp2.values["x"], -11.0; atol=1e-6)
            catch
                false
            end
            @test ok_pure_xml

            ok_opt_xml = try
                mx1 = Model("OptXmlRT"; remote=false)
                x1 = Var(mx1, 5.0; name="x", lb=0.0, ub=10.0)
                y1 = Var(mx1, 5.0; name="y", lb=0.0, ub=10.0)
                Equation!(mx1, x1 + y1 ~ 10.0)
                Objective!(mx1, (x1 - 8.0)^2 + (y1 - 8.0)^2; sense=:min)
                mx2 = Lura.load_xml(to_xml(mx1))
                sx2 = solve!(mx2)
                sx2.ok && isapprox(sx2.values["x"], 5.0; atol=1e-1) && isapprox(sx2.values["y"], 5.0; atol=1e-1)
            catch
                false
            end
            @test ok_opt_xml

            ok_unit_xml = try
                mu1 = Model("UnitXmlRT"; remote=false)
                p1 = Param(mu1, 1.0; name="p1", unit="MPa")
                p2 = Param(mu1, 500.0; name="p2", unit="kPa")
                pt = Var(mu1, 100.0; name="pt", unit="kPa")
                Equation!(mu1, pt ~ p1 + p2)
                mu2 = Lura.load_xml(to_xml(mu1))
                su2 = solve!(mu2)
                su2.ok && isapprox(su2.values["pt"], 1500.0; atol=1e-4)
            catch
                false
            end
            @test ok_unit_xml

            # 纯 XML 多任务加载不得把所有任务的 <observable> 重复堆进 tasks[1] 而清空 tasks[2]
            ok_pure_multitask = try
                mmt = Model("PureXmlMultiTask"; remote=false)
                xm = Var(mmt, 1.0; name="x")
                Equation!(mmt, xm ~ 5.0)
                add_task!(mmt, SteadyTask("t1"; observables=["x"]))
                add_task!(mmt, SteadyTask("t2"; observables=["x"]))
                xml_pmt = replace(to_xml(mmt), r"<\?esml-t-canonical[\s\S]*?\?>" => "")
                mmt2 = Lura.load_xml(xml_pmt)
                length(mmt2.tasks) == 2 &&
                    mmt2.tasks[1].observables == ["x"] &&
                    mmt2.tasks[2].observables == ["x"]
            catch
                false
            end
            @test ok_pure_multitask

            # 错误 XML 命名空间（http:// 非 https:// 或 v2 非 v3）与损坏 XML 应抛清晰中文异常
            for bad_ns in (
                "<?xml version=\"1.0\"?><esml xmlns=\"http://www.ai4energy.cn/esml/v3\"/>",
                "<?xml version=\"1.0\"?><esml xmlns=\"https://www.ai4energy.cn/esml/v2\"/>",
            )
                threw_ns, msg_ns, _ = _capture_error(() -> Lura.load_xml(bad_ns))
                @test threw_ns && _contains_chinese(msg_ns)
            end
            ok_badxml = if isdefined(Lura, :load_xml)
                threw_x, msg_x, _ = _capture_error(() -> Lura.load_xml("<broken><xml"))
                threw_x && _contains_chinese(msg_x)
            else
                false
            end
            @test ok_badxml
        end

        @testset "4.3 remote=true 缺 ESML_SERVER_URL、禁旧变量兜底、非法 URL、/v1/jobs 真实抓包与 AbstractBackend" begin
            # 1) 缺 ESML_SERVER_URL 报错且为中文
            threw_missing, msg_missing, _ = withenv("ESML_SERVER_URL" => nothing, "ESML_SERVER" => nothing) do
                _capture_error(() -> Model("NoHost"; remote=true))
            end
            @test threw_missing
            @test _contains_chinese(msg_missing)
            @test occursin("ESML_SERVER_URL", msg_missing)

            # 2) 严禁 ESML_SERVER_URI / ESML_SERVER 等非标准变量静默兜底
            legacy_env_key = "ESML_SERVER_URI"
            threw_legacy1, _, _ = withenv("ESML_SERVER_URL" => nothing, legacy_env_key => "http://example.com") do
                _capture_error(() -> Model("NonStandardEnv"; remote=true))
            end
            @test threw_legacy1

            threw_legacy2, _, _ = withenv("ESML_SERVER_URL" => nothing, "ESML_SERVER" => "http://example.com") do
                _capture_error(() -> Model("LegacyEsmlEnv"; remote=true))
            end
            @test threw_legacy2

            # 3) 非法 URL（含 host 参数与环境变量注入 / CRLF）立即报错
            for bad_url in (
                "not-a-url",
                "ftp://evil.example",
                "file:///etc/passwd",
                "http://",
                "https://",
                "   ",
                "javascript:alert(1)",
                "http://bad host/path",
                "http://127.0.0.1:8080\r\nX-Inject: 1",
                "http://example.com:99999",
                "http://example.com:0",
            )
                threw_url, msg_url, _ = _capture_error(() -> Model("BadUrl"; remote=true, host=bad_url))
                @test threw_url
                @test _contains_chinese(msg_url)
            end

            threw_env_bad, msg_env_bad, _ = withenv("ESML_SERVER_URL" => "ftp://bad.example") do
                _capture_error(() -> Model("BadEnvUrl"; remote=true))
            end
            @test threw_env_bad
            @test _contains_chinese(msg_env_bad)

            # 4) 远端提交协议：扫描全部 src/*.jl + 真实本地 Sockets Mock Server 完整 3 步异步抓包
            #    POST /v1/jobs -> GET /v1/jobs/{id} -> GET /v1/jobs/{id}/result（含 Bearer 鉴权校验）
            all_src = join([read(joinpath(REPO_ROOT, "src", f), String) for f in readdir(joinpath(REPO_ROOT, "src")) if endswith(f, ".jl")], "\n")
            @test occursin("/v1/jobs", all_src)
            @test !occursin("/api/v1/solve", all_src)

            captured_reqs = String[]
            captured_auths = String[]
            port, server = listenany(ip"127.0.0.1", 0)
            srv_task = @async begin
                try
                    for step in 1:3
                        sock = accept(server)
                        try
                            req_line = readline(sock)
                            push!(captured_reqs, req_line)
                            content_len = 0
                            auth_hdr = ""
                            while true
                                line = readline(sock)
                                isempty(line) && break
                                low = lowercase(line)
                                if startswith(low, "content-length:")
                                    content_len = parse(Int, strip(split(line, ":", limit=2)[2]))
                                elseif startswith(low, "authorization:")
                                    auth_hdr = strip(split(line, ":", limit=2)[2])
                                end
                            end
                            push!(captured_auths, auth_hdr)
                            content_len > 0 && read(sock, content_len)
                            resp_body = if step == 1
                                "{\"id\":\"job-rt-4\",\"status\":\"queued\"}"
                            elseif step == 2
                                "{\"id\":\"job-rt-4\",\"status\":\"succeeded\"}"
                            else
                                "{\"ok\":true,\"result\":{\"ok\":true,\"observables\":{\"m.x\":42.0}}}"
                            end
                            write(sock, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: $(ncodeunits(resp_body))\r\nConnection: close\r\n\r\n$(resp_body)")
                            flush(sock)
                        finally
                            close(sock)
                        end
                    end
                finally
                    close(server)
                end
            end
            sol_rm = withenv(
                "http_proxy" => nothing, "https_proxy" => nothing,
                "HTTP_PROXY" => nothing, "HTTPS_PROXY" => nothing,
                "all_proxy" => nothing, "ALL_PROXY" => nothing,
                "NO_PROXY" => "127.0.0.1,localhost",
            ) do
                rb = RemoteBackend("http://127.0.0.1:$(port)"; api_key="tok-red-4", timeout=5.0, poll_interval=0.01)
                m_rm = Model("MockRemoteAsync"; backend=rb)
                xr = Var(m_rm, 1.0; name="x")
                Equation!(m_rm, xr ~ 42.0)
                solve!(m_rm)
            end
            try
                wait(srv_task)
            catch
            end
            @test length(captured_reqs) == 3
            @test length(captured_reqs) >= 1 && startswith(captured_reqs[1], "POST /v1/jobs")
            @test length(captured_reqs) >= 2 && startswith(captured_reqs[2], "GET /v1/jobs/job-rt-4")
            @test length(captured_reqs) >= 3 && startswith(captured_reqs[3], "GET /v1/jobs/job-rt-4/result")
            @test all(a -> a == "Bearer tok-red-4", captured_auths)
            @test all(r -> !occursin("/api/v1/solve", r), captured_reqs)
            @test sol_rm.ok && isapprox(sol_rm.values["x"], 42.0; atol=1e-6)

            # 4b) 远端同步直返 {"ok":false,"observables":{}} 与异步外层 {"ok":false,"result":{"observables":{}}} 均必须报错，严禁静默返回 ok=true！
            threw_sync_fail, msg_sync_fail, _ = _capture_error(() -> begin
                rb_fail = RemoteBackend("http://mock.local"; transport=(m, u, h, body) -> (200, "{\"ok\":false,\"observables\":{},\"message\":\"singular jacobian\"}"))
                m_rf = Model("RemoteSyncFail"; backend=rb_fail)
                xrf = Var(m_rf, 1.0; name="x")
                Equation!(m_rf, xrf ~ 2.0)
                solve!(m_rf)
            end)
            @test threw_sync_fail
            @test _contains_chinese(msg_sync_fail)

            threw_outer_fail, msg_outer_fail, _ = _capture_error(() -> begin
                rb_of = RemoteBackend("http://mock.local"; poll_interval=0.0, transport=(meth, u, h, body) -> begin
                    if meth == "POST"
                        return (200, "{\"id\":\"j_of\",\"status\":\"succeeded\"}")
                    else
                        return (200, "{\"ok\":false,\"error\":\"quota exceeded\",\"result\":{\"observables\":{}}}")
                    end
                end)
                m_of = Model("RemoteOuterFail"; backend=rb_of)
                xof = Var(m_of, 99.0; name="x")
                Equation!(m_of, xof ~ 2.0)
                solve!(m_of)
            end)
            @test threw_outer_fail
            @test _contains_chinese(msg_outer_fail)

            # 4c) 远端异步作业失败 (status=failed) 与轮询超时必须给出清晰中文诊断
            threw_rfail, msg_rfail, _ = _capture_error(() -> begin
                rb_stf = RemoteBackend("http://mock.local"; poll_interval=0.0, transport=(meth, u, h, body) -> (200, "{\"id\":\"j_f\",\"status\":\"failed\",\"error\":\"diverged\"}"))
                m_stf = Model("RemoteStatusFail"; backend=rb_stf)
                xstf = Var(m_stf, 1.0; name="x")
                Equation!(m_stf, xstf ~ 2.0)
                solve!(m_stf)
            end)
            @test threw_rfail && _contains_chinese(msg_rfail)

            threw_rto, msg_rto, _ = _capture_error(() -> begin
                rb_sto = RemoteBackend("http://mock.local"; timeout=0.05, poll_interval=0.01, transport=(meth, u, h, body) -> (200, "{\"id\":\"j_to\",\"status\":\"queued\"}"))
                m_sto = Model("RemoteStatusTimeout"; backend=rb_sto)
                xsto = Var(m_sto, 1.0; name="x")
                Equation!(m_sto, xsto ~ 2.0)
                solve!(m_sto)
            end)
            @test threw_rto && _contains_chinese(msg_rto) && occursin("超时", msg_rto)

            # 5) 铁律 #1: 多重分发后端抽象 AbstractBackend / LocalBackend / RemoteBackend
            @test isdefined(Lura, :AbstractBackend)
            @test isdefined(Lura, :LocalBackend)
            @test isdefined(Lura, :RemoteBackend)
        end

        @testset "4.4 全仓零泄露与零外部依赖审计（内网 IP / 本机路径 / Project.toml）" begin
            forbidden_res = [
                ("内网IP-192.168", r"\b192\.168\.\d{1,3}\.\d{1,3}\b"),
                ("内网IP-10.x", r"\b10\.\d{1,3}\.\d{1,3}\.\d{1,3}\b"),
                ("内网IP-172.16-31", r"\b172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b"),
                ("内网IP-Tailscale-100.x", r"\b100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b"),
                ("硬编码本机路径", Regex("/ho" * "me/")),
            ]

            scan_files = String[]
            for rel in ("src", "test", "examples", "README.md", "Project.toml")
                p = joinpath(REPO_ROOT, rel)
                if isfile(p)
                    push!(scan_files, p)
                elseif isdir(p)
                    for (root, _, files) in walkdir(p)
                        for f in files
                            endswith(f, "test_redteam.jl") && continue
                            push!(scan_files, joinpath(root, f))
                        end
                    end
                end
            end

            leaks = String[]
            for f in scan_files
                content = read(f, String)
                for (tag, re) in forbidden_res
                    if occursin(re, content)
                        push!(leaks, "$(relpath(f, REPO_ROOT)) => $tag")
                    end
                end
            end
            @test isempty(leaks)

            # 零外部依赖校验：Project.toml [deps] 仅允许 Julia stdlib
            allowed_stdlib = Set(["Downloads", "Libdl", "Printf", "Test", "LinearAlgebra", "Sockets", "Dates", "Logging", "Base64", "SHA", "UUIDs"])
            proj_lines = readlines(joinpath(REPO_ROOT, "Project.toml"))
            in_deps = false
            non_stdlib_deps = String[]
            for ln in proj_lines
                s = strip(ln)
                if startswith(s, "[")
                    in_deps = (s == "[deps]")
                elseif in_deps && occursin("=", s)
                    dep_name = strip(split(s, "=", limit=2)[1])
                    !(dep_name in allowed_stdlib) && push!(non_stdlib_deps, dep_name)
                end
            end
            @test isempty(non_stdlib_deps)
            @test isfile(joinpath(REPO_ROOT, "deps", Lura.runtime_filename()))
        end

        @testset "4.5 HTML 防 XSS / 非法模型名防护 / 零依赖 JSON 解析器抗畸形崩溃" begin
            m_xss = Model("<script>alert(1)</script>"; remote=false)
            html = sprint(show, MIME"text/html"(), m_xss)
            @test !occursin("<script>", html)
            @test occursin("&lt;script&gt;", html)

            # 含空格/连字符模型名应清洗或抛出清晰中文报错（而非透传底层 ESML-P000）
            threw_badname, msg_badname, _ = _capture_error(() -> begin
                mbn = Model("My Bad-Model"; remote=false)
                xb = Var(mbn, 1.0; name="x")
                Equation!(mbn, xb ~ 2.0)
                solve!(mbn)
            end)
            @test !threw_badname || (_contains_chinese(msg_badname) && !occursin("ESML-P000", msg_badname))

            # 手写 JSON 解析器：严格词法校验、UTF-16 代理对、防截断 BoundsError 与大数 OverflowError
            threw_j1, _, _ = _capture_error(() -> Lura._json_parse("txxx"))
            @test threw_j1
            threw_j2, _, _ = _capture_error(() -> Lura._json_parse("123abc"))
            @test threw_j2

            # UTF-16 代理对 \uD83D\uDE00 应正确解码为 "😀"
            @test try
                Lura._json_parse("\"\\uD83D\\uDE00\"") == "😀"
            catch
                false
            end

            # 截断畸形 JSON 必须抛友好 ErrorException（不得裸抛 BoundsError）
            for trunc_json in ("\"abc\\", "\"\\u12\"", "[1,2", "{\"a\":1")
                threw_t, msg_t, err_t = _capture_error(() -> Lura._json_parse(trunc_json))
                @test threw_t && !(err_t isa BoundsError) && _contains_chinese(msg_t)
            end

            # 超大整数应优雅降级为 Float64/BigInt，不得抛 OverflowError 崩溃
            @test try
                v_big = Lura._json_parse("99999999999999999999999")
                v_big isa Real && isfinite(Float64(v_big))
            catch
                false
            end

            # RFC 8259 严格数字词法：禁止前导 `+` 号、前导零 `01`/`-01`、残缺小数 `.5`/`1.` 与残缺指数 `1e`，且须输出清晰中文报错
            for bad_jnum in ("+123", "--1", ".5", "1.", "01", "-01", "1e")
                threw_jn, msg_jn, _ = _capture_error(() -> Lura._json_parse(bad_jnum))
                @test threw_jn && _contains_chinese(msg_jn)
            end
        end
    end
end
