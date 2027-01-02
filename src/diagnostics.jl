# 模型预检 check(m) 与精确残差表 residuals(m)

function _build_si_env(m::Model; use_init::Bool=false)::Dict{String,Float64}
    env = Dict{String,Float64}()
    for p in m.params
        env[p.esml_name] = unit_to_si(p.val, p.unit)
    end
    for v in m.vars
        raw_val = use_init ? v.init : v.val
        env[v.esml_name] = unit_to_si(raw_val, v.unit)
    end
    return env
end

function _build_si_derivs(m::Model)::Dict{String,Float64}
    derivs = Dict{String,Float64}()
    res = m.last_result
    res === nothing && return derivs
    times = res.times
    length(times) >= 2 || return derivs
    dt_last = times[end] - times[end - 1]
    dt_last > 0.0 || return derivs
    for v in m.vars
        if length(v.trajectory) >= 2
            y1 = unit_to_si(v.trajectory[end], v.unit)
            y0 = unit_to_si(v.trajectory[end - 1], v.unit)
            derivs[v.esml_name] = (y1 - y0) / dt_last
        end
    end
    return derivs
end

"""
    check(m::Model; backend=m.backend, mode=nothing, tspan=(0.0, 10.0), dt=0.1) -> CheckReport

在求解前对模型进行自由度、变量规模、上下界、物性初值物理域与 ESML 内核语法/量纲全面预检：
- 自由度统计：`dof = n_vars - n_eqs`（稳态/动态自动提示欠定或过定）
- 规模检查：超出本地社区版限制（≤ 256 变量/方程、≤ 32 优化决策变量）时自动预警并提示切换 `RemoteBackend`
- 符号 `props(...)` 初值物理域检查（防止 `T <= 0`、`p < p_min`、`x` 越界、全工质三相点以下初值）
- 调用本地社区运行库的 `esml_public_check` 校验 ESML-T 语法与量纲一致性
"""
function check(
    m::Model;
    backend::AbstractBackend=m.backend,
    mode::Union{Nothing,Symbol}=nothing,
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
)::CheckReport
    actual_mode = mode === nothing ? _infer_mode(m) : mode
    n_params = length(m.params)
    n_vars = length(m.vars)
    n_eqs = count(e -> e.op == "=", m.eqs)
    n_ineqs = count(e -> e.op != "=", m.eqs)
    n_bounds = count(v -> v.lb !== nothing, m.vars) + count(v -> v.ub !== nothing, m.vars)
    dof = n_vars - n_eqs
    n_decisions = if actual_mode == :optimize
        state_vars, _ = _match_opt_state_vars(m)
        max(0, n_vars - length(state_vars))
    else
        0
    end
    exceeds_local = (n_vars > _LOCAL_MAX_VARS) || (n_eqs > _LOCAL_MAX_EQS) || (n_decisions > _LOCAL_MAX_DECISIONS)

    warnings = String[]
    errors = String[]

    if n_vars == 0
        push!(errors, "模型未声明任何变量，无法求解。")
    elseif n_eqs == 0 && n_ineqs == 0 && m.objective === nothing
        push!(errors, "模型未声明任何方程或目标函数，无法求解。")
    end

    if actual_mode in (:steady, :simulate)
        if dof > 0
            push!(warnings, "模型欠定（自由度 DOF = $(dof) > 0：$(n_vars) 个变量，仅 $(n_eqs) 个等式方程），请补充 $(dof) 个方程或将部分变量改为参数。")
        elseif dof < 0
            push!(warnings, "模型过定（自由度 DOF = $(dof) < 0：$(n_vars) 个变量，但有 $(n_eqs) 个等式方程），可能存在冗余或冲突方程。")
        end
        if actual_mode == :steady && any(e -> has_derivative(e.lhs) || has_derivative(e.rhs), m.eqs)
            push!(warnings, "当前以稳态模式 (:steady) 检查含微分项 D(...) 的模型：内核在稳态模式下不会自动把微分项置零求解平衡点。（修复建议：动态演化请使用 :simulate / SimulateTask，求平衡点请显式写 `0.0 ~ ...`。）")
        end
    elseif actual_mode == :optimize
        if dof < 0
            push!(warnings, "优化模型等式约束数 ($(n_eqs)) 大于变量数 ($(n_vars))，可行域可能过约束。")
        end
        if m.objective === nothing
            push!(errors, "优化模式缺少目标函数（请使用 @objective 或 Objective! 声明）。")
        end
    end

    if actual_mode == :simulate
        t0_f, t1_f = Float64(tspan[1]), Float64(tspan[2])
        if !isfinite(t0_f) || !isfinite(t1_f) || t1_f < t0_f
            push!(errors, "动态仿真时间区间 tspan=($(t0_f), $(t1_f)) 不合法（起止时间须为有限实数且终点不小于起点）。")
        end
        dt_f = Float64(dt)
        if !isfinite(dt_f) || dt_f <= 0.0
            push!(errors, "动态仿真时间步长 dt=$(dt) 必须为正有限实数。")
        end
    end

    for p in m.params
        if !isfinite(p.val)
            push!(errors, "参数 \"$(p.name)\" 数值为非有限数 ($(p.val))，无法求解。")
        end
    end

    # 未使用变量检测与变量有限性/上下界校验
    known_vars = Set{String}(v.esml_name for v in m.vars)
    used_vars = Set{String}()
    for eq in m.eqs
        collect_vars!(used_vars, eq.lhs, known_vars)
        collect_vars!(used_vars, eq.rhs, known_vars)
    end
    if m.objective !== nothing
        collect_vars!(used_vars, m.objective[2], known_vars)
    end
    for v in m.vars
        if !(v.esml_name in used_vars)
            push!(warnings, "变量 \"$(v.name)\" 未在任何方程或目标函数中出现。")
        end
        if !isfinite(v.init)
            push!(errors, "变量 \"$(v.name)\" 初值为非有限数 ($(v.init))，无法求解。")
        end
        if v.lb !== nothing && !isfinite(v.lb)
            push!(errors, "变量 \"$(v.name)\" 下界为非有限数 ($(v.lb))。")
        end
        if v.ub !== nothing && !isfinite(v.ub)
            push!(errors, "变量 \"$(v.name)\" 上界为非有限数 ($(v.ub))。")
        end
        if v.lb !== nothing && v.ub !== nothing && isfinite(v.lb) && isfinite(v.ub) && v.lb > v.ub
            push!(errors, "变量 \"$(v.name)\" 下界 ($(v.lb)) 大于上界 ($(v.ub))。")
        end
        if v.lb !== nothing && isfinite(v.init) && isfinite(v.lb) && v.init < v.lb
            push!(warnings, "变量 \"$(v.name)\" 初值 ($(v.init)) 小于下界 ($(v.lb))。")
        end
        if v.ub !== nothing && isfinite(v.init) && isfinite(v.ub) && v.init > v.ub
            push!(warnings, "变量 \"$(v.name)\" 初值 ($(v.init)) 大于上界 ($(v.ub))。")
        end
    end

    # 无量纲变量尺度悬殊预警（跨度 > 1e8 时提示对 O(1) 与 O(1e6+) 混联方程做无量纲化缩放）
    unitless_mags = Float64[abs(v.init) for v in m.vars if v.unit === nothing && isfinite(v.init) && v.init != 0.0]
    if length(unitless_mags) >= 2
        mag_min, mag_max = extrema(unitless_mags)
        if mag_max / mag_min >= 1e8
            push!(warnings, "无量纲变量初值量级跨度悬殊 ($(Printf.@sprintf("%.2e", mag_min)) .. $(Printf.@sprintf("%.2e", mag_max)))，建议对大尺度物理量做无量纲化缩放以提高非线性求解精度。")
        end
    end

    # 符号 props(...) 初值物理域护栏检查
    pcalls = LuraPropsCall[]
    for eq in m.eqs
        collect_props_calls!(pcalls, eq.lhs)
        collect_props_calls!(pcalls, eq.rhs)
    end
    if m.objective !== nothing
        collect_props_calls!(pcalls, m.objective[2])
    end
    if !isempty(pcalls)
        init_env = _build_si_env(m; use_init=true)
        empty_d = Dict{String,Float64}()
        for pc in pcalls
            v1 = eval_node(pc.arg1, init_env, empty_d)
            v2 = eval_node(pc.arg2, init_env, empty_d)
            try
                if pc.mode === :tp
                    _validate_props_tp(pc.fluid, v1, v2; prop=pc.prop)
                else
                    _validate_props_tx(pc.fluid, v1, v2; prop=pc.prop)
                end
            catch err
                push!(warnings, "符号物性调用 $(display_expr(pc)) 在当前初值下超出物理域：$(sprint(showerror, err))")
            end
        end
    end

    if exceeds_local
        dec_part = actual_mode == :optimize ? ", $(n_decisions) 优化决策变量" : ""
        msg = "模型规模 ($(n_vars) 变量, $(n_eqs) 方程$(dec_part)) 超过本地社区内核上限 ($(_LOCAL_MAX_VARS) 变量 / $(_LOCAL_MAX_EQS) 方程 / $(_LOCAL_MAX_DECISIONS) 优化决策变量)"
        if backend isa LocalBackend
            push!(warnings, msg * "，建议切换至 RemoteBackend(ENV[\"ESML_SERVER_URL\"]) 求解。")
        else
            push!(warnings, msg * "，当前已配置远端后端 $(backend_label(backend))。")
        end
    end

    # 内核语法与量纲检查
    kernel_ok = false
    kernel_code = nothing
    kernel_message = ""
    try
        esml_src = to_esml(m; mode=actual_mode, tspan=tspan, dt=dt)
        kres = ffi_check(esml_src)
        kernel_ok = get(kres, "ok", false) === true
        kc = get(kres, "code", nothing)
        kernel_code = kc === nothing ? nothing : string(kc)
        kernel_message = string(something(get(kres, "message", kernel_ok ? "ok" : "内核校验失败"), ""))
        if !kernel_ok
            push!(errors, "ESML 内核校验失败 [$(something(kernel_code, "ERR"))]: $(kernel_message)")
        end
    catch err
        kernel_ok = false
        kernel_message = sprint(showerror, err)
        push!(errors, "ESML 生成或校验异常: $(kernel_message)")
    end

    overall_ok = isempty(errors) && kernel_ok
    return CheckReport(
        overall_ok,
        actual_mode,
        n_params,
        n_vars,
        n_eqs,
        n_ineqs,
        n_bounds,
        dof,
        exceeds_local,
        kernel_ok,
        kernel_code,
        kernel_message,
        warnings,
        errors,
    )
end

"""
    residuals(m::Model; atol=1e-6) -> ResidualTable

按当前变量值（自动统一换算至 SI 基准单位）计算模型所有方程与边界约束的精确残差表。
- 等式 `lhs = rhs`：`residual = lhs - rhs`，`violation = abs(residual)`
- 不等式 `lhs <= rhs`：`violation = max(0, lhs - rhs)`
- 不等式 `lhs >= rhs`：`violation = max(0, rhs - lhs)`
- 动态含 `D(x)` 方程：利用末步轨迹有限差分估计导数并给出残差备注
"""
function residuals(m::Model; atol::Real=1e-6)::ResidualTable
    tol = Float64(atol)
    env = _build_si_env(m; use_init=false)
    derivs = _build_si_derivs(m)
    entries = ResidualEntry[]

    for (i, eq) in enumerate(m.eqs)
        ename = eq.name === nothing ? "e$(i)" : eq.name
        expr_str = "$(display_expr(eq.lhs)) $(eq.op) $(display_expr(eq.rhs))"
        is_ode = has_derivative(eq.lhs) || has_derivative(eq.rhs)
        domain_err_msg = nothing
        lval = NaN
        rval = NaN
        try
            lval = eval_node(eq.lhs, env, derivs)
            rval = eval_node(eq.rhs, env, derivs)
        catch err
            if err isa DomainError
                domain_err_msg = sprint(showerror, err)
            else
                rethrow(err)
            end
        end
        res = lval - rval
        abs_res = abs(res)
        viol = if !isfinite(res)
            NaN
        elseif eq.op == "="
            abs_res
        elseif eq.op == "<="
            max(0.0, res)
        elseif eq.op == ">="
            max(0.0, -res)
        else
            abs_res
        end
        sat = isfinite(viol) && (viol <= tol)
        note = if domain_err_msg !== nothing
            "物性求值越界（$(domain_err_msg)）"
        elseif is_ode
            isfinite(res) ? "动态方程（末步有限差分近似导数）" : "动态方程（未求解或无轨迹）"
        else
            ""
        end
        push!(entries, ResidualEntry(ename, expr_str, eq.op, lval, rval, res, abs_res, viol, sat, note))
    end

    # 附加变量边界约束残差检查（以变量自身单位呈现）
    for v in m.vars
        if v.lb !== nothing
            viol = max(0.0, v.lb - v.val)
            sat = viol <= tol
            push!(entries, ResidualEntry(
                "lb($(v.name))",
                "$(v.name) >= $(v.lb)",
                ">=",
                v.val,
                v.lb,
                v.val - v.lb,
                abs(v.val - v.lb),
                viol,
                sat,
                "变量下界",
            ))
        end
        if v.ub !== nothing
            viol = max(0.0, v.val - v.ub)
            sat = viol <= tol
            push!(entries, ResidualEntry(
                "ub($(v.name))",
                "$(v.name) <= $(v.ub)",
                "<=",
                v.val,
                v.ub,
                v.val - v.ub,
                abs(v.val - v.ub),
                viol,
                sat,
                "变量上界",
            ))
        end
    end

    finite_abs = [e.abs_residual for e in entries if e.op == "=" && isfinite(e.abs_residual)]
    finite_viol = [e.violation for e in entries if isfinite(e.violation)]
    max_abs = isempty(finite_abs) ? 0.0 : maximum(finite_abs)
    max_viol = isempty(finite_viol) ? 0.0 : maximum(finite_viol)
    all_sat = all(e -> e.satisfied, entries)
    return ResidualTable(entries, max_abs, max_viol, all_sat, tol)
end
