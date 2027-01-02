# 求解后端多重分发：LocalBackend vs RemoteBackend (/v1/jobs 标准协议)

const _LOCAL_MAX_VARS = 256
const _LOCAL_MAX_EQS = 256
const _LOCAL_MAX_DECISIONS = 32

const _REMOTE_DONE_STATES = Set{String}(["succeeded", "completed", "done", "finished", "ok"])
const _REMOTE_FAIL_STATES = Set{String}(["failed", "error", "errored", "cancelled", "canceled", "rejected", "timed_out", "timeout", "expired"])

backend_label(::LocalBackend) = "local"
backend_label(b::RemoteBackend) = "remote ($(b.url))"

# ---------------------------------------------------------------------------
# 底层 HTTP 请求层（支持自定义 transport 注入以便离线单测 /v1/jobs 状态机）
# ---------------------------------------------------------------------------

function _http_json_request(
    b::RemoteBackend,
    method::String,
    url::String,
    headers::Vector{Pair{String,String}},
    body::Union{Nothing,String}=nothing;
    timeout::Float64=b.timeout,
)::Tuple{Int,String}
    if b.transport !== nothing
        return b.transport(method, url, headers, body)
    end
    out_io = IOBuffer()
    req_kwargs = Dict{Symbol,Any}(
        :method => method,
        :output => out_io,
        :headers => headers,
        :timeout => max(0.05, timeout),
        :throw => false,
    )
    if body !== nothing
        req_kwargs[:input] = IOBuffer(body)
    end
    resp = Downloads.request(url; req_kwargs...)
    if resp isa Downloads.RequestError
        error("远端 ESML 服务请求失败 ($(method) $(url)): $(resp.message)")
    end
    return (Int(resp.status), String(take!(out_io)))
end

function _remote_headers(b::RemoteBackend; has_body::Bool=false)::Vector{Pair{String,String}}
    hdrs = Pair{String,String}["Accept" => "application/json"]
    has_body && push!(hdrs, "Content-Type" => "application/json")
    if b.api_key !== nothing
        push!(hdrs, "Authorization" => "Bearer $(b.api_key)")
        push!(hdrs, "X-Ai4E-Key" => b.api_key)
    end
    return hdrs
end

function _remote_jobs_base(b::RemoteBackend)::String
    base = rstrip(b.url, '/')
    if endswith(base, "/v1/jobs")
        return base
    elseif endswith(base, "/v1")
        return base * "/jobs"
    else
        return base * "/v1/jobs"
    end
end

"""
    run_source(backend::LocalBackend, src::AbstractString; task=nothing) -> Dict{String,Any}
    run_source(backend::RemoteBackend, src::AbstractString; task=nothing) -> Dict{String,Any}

按后端类型多重分发执行 ESML-T / XML 源码：
- `LocalBackend`：直接调用本地社区运行库（如 `libesml-3.0.1-20270102-linux-x86_64.so`）内存求解；
- `RemoteBackend`：遵循标准 `/v1/jobs` 三步异步协议
  1. `POST /v1/jobs` 提交作业
  2. `GET /v1/jobs/{id}` 轮询状态直至终态
  3. `GET /v1/jobs/{id}/result` 获取求解结果
"""
function run_source(::LocalBackend, src::AbstractString; task::Union{Nothing,AbstractString,Symbol}=nothing)::Dict{String,Any}
    return ffi_run(src; task=(task === nothing ? nothing : String(task)))
end

function run_source(b::RemoteBackend, src::AbstractString; task::Union{Nothing,AbstractString,Symbol}=nothing)::Dict{String,Any}
    jobs_url = _remote_jobs_base(b)
    t_deadline = time() + b.timeout

    # 1) POST /v1/jobs
    src_str = String(src)
    fmt = startswith(lstrip(src_str), "<") ? "esml-xml" : "esml-t"
    payload = Dict{String,Any}(
        "source" => src_str,
        "esml" => src_str,
        "format" => fmt,
    )
    task !== nothing && (payload["task"] = String(task))
    status, raw = _http_json_request(b, "POST", jobs_url, _remote_headers(b; has_body=true), _json_stringify(payload); timeout=b.timeout)
    status >= 400 && error("远端作业提交失败 HTTP $(status) ($(jobs_url)): $(raw)")

    submit_obj = _json_parse(raw)
    submit_obj isa Dict{String,Any} || error("远端 POST /v1/jobs 返回非 JSON 对象")

    # 兼容同步直返结果（先检查 ok == false 与失败终态，防止静默放行失败响应）
    submit_status = lowercase(string(something(get(submit_obj, "status", ""), "")))
    if get(submit_obj, "ok", true) === false
        code = something(get(submit_obj, "code", "REMOTE"), "REMOTE")
        msg = something(get(submit_obj, "message", get(submit_obj, "error", "远端求解失败")), "远端求解失败")
        error("远端 ESML 求解失败 [$(code)]: $(msg)")
    end
    if submit_status in _REMOTE_FAIL_STATES
        err_msg = something(get(submit_obj, "error", get(submit_obj, "message", "远端求解失败")), "远端求解失败")
        error("远端求解作业提交后即失败 [$(submit_status)]: $(err_msg)")
    end
    if haskey(submit_obj, "observables") && (isempty(submit_status) || submit_status in _REMOTE_DONE_STATES)
        return submit_obj
    end

    job_id = get(submit_obj, "id", get(submit_obj, "job_id", nothing))
    (job_id === nothing || isempty(strip(string(job_id)))) &&
        error("远端 POST /v1/jobs 响应缺少作业编号 id/job_id：$(raw)")
    jid = string(job_id)

    # 2) GET /v1/jobs/{id} 轮询作业状态
    status_url = "$(jobs_url)/$(jid)"
    state = submit_status
    while !(state in _REMOTE_DONE_STATES)
        if state in _REMOTE_FAIL_STATES
            err_msg = something(get(submit_obj, "error", get(submit_obj, "message", "远端求解失败")), "远端求解失败")
            error("远端求解作业 $(jid) 失败 [$(state)]: $(err_msg)")
        end
        remaining = t_deadline - time()
        remaining <= 0.0 && error("远端求解作业 $(jid) 超时（已超过 $(b.timeout) 秒，最后状态：$(isempty(state) ? "unknown" : state)）")

        b.poll_interval > 0.0 && sleep(min(b.poll_interval, remaining))
        rem_poll = t_deadline - time()
        rem_poll <= 0.0 && error("远端求解作业 $(jid) 超时（已超过 $(b.timeout) 秒，最后状态：$(isempty(state) ? "unknown" : state)）")
        st_code, st_raw = _http_json_request(b, "GET", status_url, _remote_headers(b); timeout=rem_poll)
        st_code >= 400 && error("远端作业状态查询失败 HTTP $(st_code) ($(status_url)): $(st_raw)")
        st_obj = _json_parse(st_raw)
        st_obj isa Dict{String,Any} || error("远端 GET /v1/jobs/$(jid) 返回非 JSON 对象")
        if get(st_obj, "ok", true) === false
            code = something(get(st_obj, "code", "REMOTE"), "REMOTE")
            msg = something(get(st_obj, "message", get(st_obj, "error", "远端求解失败")), "远端求解失败")
            error("远端求解作业 $(jid) 状态返回失败 [$(code)]: $(msg)")
        end
        submit_obj = st_obj
        state = lowercase(string(something(get(st_obj, "status", ""), "")))
        if state in _REMOTE_FAIL_STATES
            err_msg = something(get(st_obj, "error", get(st_obj, "message", "远端求解失败")), "远端求解失败")
            error("远端求解作业 $(jid) 失败 [$(state)]: $(err_msg)")
        end
    end

    # 3) GET /v1/jobs/{id}/result 获取求解结果（发起前严格核查 deadline）
    rem_res = t_deadline - time()
    rem_res <= 0.0 && error("远端求解作业 $(jid) 获取结果前已超时（超过 $(b.timeout) 秒）")
    result_url = "$(jobs_url)/$(jid)/result"
    res_code, res_raw = _http_json_request(b, "GET", result_url, _remote_headers(b); timeout=rem_res)
    res_code >= 400 && error("远端作业结果获取失败 HTTP $(res_code) ($(result_url)): $(res_raw)")
    res_obj = _json_parse(res_raw)
    res_obj isa Dict{String,Any} || error("远端 GET /v1/jobs/$(jid)/result 返回非 JSON 对象")

    # 先校验外层响应 ok == false，再解包 {"result": {...}} 并校验内层 ok == false
    if get(res_obj, "ok", true) === false
        code = something(get(res_obj, "code", "REMOTE"), "REMOTE")
        msg = something(get(res_obj, "message", get(res_obj, "error", "远端求解失败")), "远端求解失败")
        error("远端 ESML [$(code)]: $(msg)")
    end
    inner = get(res_obj, "result", nothing)
    final_obj = inner isa Dict{String,Any} ? inner : res_obj
    if get(final_obj, "ok", true) === false
        code = something(get(final_obj, "code", "REMOTE"), "REMOTE")
        msg = something(get(final_obj, "message", get(final_obj, "error", "远端求解失败")), "远端求解失败")
        error("远端 ESML [$(code)]: $(msg)")
    end
    return final_obj
end

# ---------------------------------------------------------------------------
# 结果写回与多重分发 solve! / run_task!
# ---------------------------------------------------------------------------

function _extract_times_and_series(raw::Dict{String,Any})::Tuple{Vector{Float64},Dict{String,Vector{Float64}}}
    times = Float64[]
    series_map = Dict{String,Vector{Float64}}()
    details = get(raw, "details", nothing)
    if details isa Dict{String,Any}
        traj = get(details, "trajectory", nothing)
        if traj isa Dict{String,Any}
            t_raw = get(traj, "t", nothing)
            if t_raw isa AbstractVector
                times = Float64[Float64(x) for x in t_raw]
            end
            s_raw = get(traj, "series", nothing)
            if s_raw isa Dict{String,Any}
                for (k, arr) in s_raw
                    if arr isa AbstractVector
                        series_map[String(k)] = Float64[Float64(x) for x in arr]
                    end
                end
            end
        end
    end
    return (times, series_map)
end

function _lookup_obs_entry(dict::AbstractDict{String,<:Any}, v::LuraVar)::Tuple{Bool,Any}
    _, emitted_u = infer_esml_type(v.unit; explicit=v.esml_type)
    candidates = String[]
    if emitted_u !== nothing
        push!(candidates, "m.$(v.esml_name) [$(emitted_u)]")
        push!(candidates, "$(v.esml_name) [$(emitted_u)]")
    end
    push!(candidates, "m.$(v.esml_name)")
    push!(candidates, v.esml_name)
    if v.name != v.esml_name
        emitted_u !== nothing && push!(candidates, "m.$(v.name) [$(emitted_u)]")
        push!(candidates, "m.$(v.name)")
        push!(candidates, v.name)
    end
    for k in candidates
        haskey(dict, k) && return (true, dict[k])
    end
    return (false, nothing)
end

function _check_props_point(pc::LuraPropsCall, T_val::Float64, v2_val::Float64, ctx::String)
    dom = _FLUID_DOMAINS[pc.fluid]
    (isfinite(T_val) && T_val > 0.0) ||
        throw(DomainError(T_val, "$(ctx)使符号物性 $(display_expr(pc)) 的温度 T=$(T_val) K 非正或非有限，结果无物理意义。"))
    if T_val < dom.T_triple - 1e-4
        throw(DomainError(T_val, "$(ctx)使符号物性 $(display_expr(pc)) 的温度 T=$(T_val) K 低于工质 $(pc.fluid) 三相点 ($(dom.T_triple) K)，拒绝采信发散解。"))
    end
    if T_val > dom.T_max + 1e-2
        throw(DomainError(T_val, "$(ctx)使符号物性 $(display_expr(pc)) 的温度 T=$(T_val) K 超出参考物性上限 ($(dom.T_max) K)。"))
    end
    if pc.mode === :tp
        (isfinite(v2_val) && v2_val > 0.0) ||
            throw(DomainError(v2_val, "$(ctx)使符号物性 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 非正或非有限，结果无物理意义。"))
        if v2_val < dom.p_min * (1.0 - 1e-6)
            throw(DomainError(v2_val, "$(ctx)使符号物性 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 低于参考物性有效低压下限 ($(dom.p_min) Pa)，拒绝采信发散解。"))
        end
        if v2_val > dom.p_max * (1.0 + 1e-6)
            throw(DomainError(v2_val, "$(ctx)使符号物性 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 超出参考物性上限 ($(dom.p_max / 1e6) MPa)。"))
        end
        if pc.prop == "psat" && T_val >= dom.T_crit + 1e-4
            throw(DomainError(T_val, "$(ctx)使符号物性 $(display_expr(pc)) 的温度 T=$(T_val) K 超过临界温度 ($(dom.T_crit) K)，不存在饱和蒸汽压。"))
        end
        if pc.prop == "tsat" && v2_val >= dom.p_crit * (1.0 + 1e-6)
            throw(DomainError(v2_val, "$(ctx)使符号物性 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 超过临界压力 ($(dom.p_crit / 1e6) MPa)，不存在饱和温度。"))
        end
    else
        if T_val >= dom.T_crit + 1e-4
            throw(DomainError(T_val, "$(ctx)使两相符号物性 $(display_expr(pc)) 的温度 T=$(T_val) K 超过临界温度 ($(dom.T_crit) K)。"))
        end
        (isfinite(v2_val) && -1e-4 <= v2_val <= 1.0 + 1e-4) ||
            throw(DomainError(v2_val, "$(ctx)使两相符号物性 $(display_expr(pc)) 的干度 x=$(v2_val) 超出 [0, 1] 物理域。"))
    end
    return nothing
end

function _validate_solved_props_domain(m::Model, times::Vector{Float64}=Float64[])
    pcalls = LuraPropsCall[]
    for eq in m.eqs
        collect_props_calls!(pcalls, eq.lhs)
        collect_props_calls!(pcalls, eq.rhs)
    end
    m.objective !== nothing && collect_props_calls!(pcalls, m.objective[2])
    isempty(pcalls) && return nothing

    base_env = Dict{String,Float64}()
    for p in m.params
        base_env[p.esml_name] = unit_to_si(p.val, p.unit)
    end
    env = copy(base_env)
    for v in m.vars
        env[v.esml_name] = unit_to_si(v.val, v.unit)
    end
    empty_d = Dict{String,Float64}()
    for pc in pcalls
        T_val = eval_node(pc.arg1, env, empty_d)
        v2_val = eval_node(pc.arg2, env, empty_d)
        _check_props_point(pc, T_val, v2_val, "求解结果")
    end

    # 动态仿真时逐轨迹点复核符号 props(...) 状态，防止轨迹中途跌破三相点或低压/高压越界被终值掩盖
    n_pts = maximum((length(v.trajectory) for v in m.vars); init=0)
    if n_pts >= 2
        step_env = copy(base_env)
        for k in 1:n_pts
            for v in m.vars
                if k <= length(v.trajectory)
                    step_env[v.esml_name] = unit_to_si(v.trajectory[k], v.unit)
                else
                    step_env[v.esml_name] = unit_to_si(v.val, v.unit)
                end
            end
            t_label = k <= length(times) ? "动态仿真轨迹点 #$(k) (t=$(Printf.@sprintf("%.4g", times[k])) s)" : "动态仿真轨迹点 #$(k)"
            for pc in pcalls
                T_val = eval_node(pc.arg1, step_env, empty_d)
                v2_val = eval_node(pc.arg2, step_env, empty_d)
                _check_props_point(pc, T_val, v2_val, t_label)
            end
        end
    end
    return nothing
end

function _apply_solution!(
    m::Model,
    raw::Dict{String,Any},
    actual_mode::Symbol,
    backend::AbstractBackend,
    task_name::String,
    elapsed_ms::Float64;
    disp::Bool=false,
    active_obs::Union{Nothing,Vector{String}}=nothing,
)::SolveResult
    obs = get(raw, "observables", Dict{String,Any}())
    obs_dict = obs isa Dict{String,Any} ? obs : Dict{String,Any}()
    times, raw_series = _extract_times_and_series(raw)

    obs_filter = (active_obs === nothing || isempty(active_obs)) ? nothing : Set{String}(active_obs)
    vals = Dict{String,Float64}()
    units_map = Dict{String,String}()
    trajs = Dict{String,Vector{Float64}}()
    missing_vars = String[]

    for v in m.vars
        v.unit !== nothing && (units_map[v.name] = v.unit)
        expect_var = obs_filter === nothing || (v.name in obs_filter || v.esml_name in obs_filter || ("m." * v.esml_name) in obs_filter)

        ser_found, ser = _lookup_obs_entry(raw_series, v)
        if ser_found && ser isa Vector{Float64} && !isempty(ser)
            all(isfinite, ser) || error("求解结果中变量 \"$(v.name)\" 的动态轨迹包含非有限数值 (NaN / Inf)，拒绝采信。")
            v.trajectory = copy(ser)
            trajs[v.name] = copy(ser)
        else
            v.trajectory = Float64[]
        end

        found, raw_v = _lookup_obs_entry(obs_dict, v)
        if found
            if raw_v === nothing
                error("求解结果中变量 \"$(v.name)\" 的观测值为 null（缺失有效数值），拒绝静默保留初值返回成功。")
            elseif raw_v isa Real
                fv = Float64(raw_v)
                isfinite(fv) || error("求解结果中变量 \"$(v.name)\" 为非有限数值 ($(fv))，拒绝采信。")
                v.val = fv
                vals[v.name] = fv
            elseif raw_v isa AbstractVector && !isempty(raw_v)
                vec_f = Float64[]
                for x in raw_v
                    (x isa Real && isfinite(Float64(x))) || error("求解结果中变量 \"$(v.name)\" 序列包含非法或非有限值，拒绝采信。")
                    push!(vec_f, Float64(x))
                end
                v.trajectory = vec_f
                v.val = vec_f[end]
                vals[v.name] = v.val
                trajs[v.name] = copy(vec_f)
            else
                error("求解结果中变量 \"$(v.name)\" 返回了空或无法解析的观测值 ($(repr(raw_v)))。")
            end
        elseif !isempty(v.trajectory)
            v.val = v.trajectory[end]
            vals[v.name] = v.val
        elseif expect_var
            push!(missing_vars, v.name)
        end
    end

    if !isempty(m.vars) && (isempty(vals) || !isempty(missing_vars))
        miss_str = isempty(missing_vars) ? join([v.name for v in m.vars], ", ") : join(missing_vars, ", ")
        error("求解结果缺少模型变量观测值（缺失：[$(miss_str)]），拒绝静默保留旧初值冒充收敛解。")
    end

    # 求解后复核模型中所有符号 props(...) 的终值与动态轨迹物理域（拦截明显越界发散）
    _validate_solved_props_domain(m, times)

    obj_raw = get(raw, "objective", nothing)
    obj_val = obj_raw isa Real ? Float64(obj_raw) : nothing
    blabel = backend_label(backend)
    res = SolveResult(true, actual_mode, blabel, task_name, elapsed_ms, vals, units_map, times, trajs, obj_val, raw)
    m.last_result = res

    if disp
        Printf.@printf("[Lura.jl] %s (%s | task=%s) ok=true in %.2f ms\n", String(actual_mode), blabel, task_name, elapsed_ms)
        for v in m.vars
            u_str = v.unit === nothing ? "" : " [$(v.unit)]"
            Printf.@printf("  %-14s = %.8g%s\n", v.name, v.val, u_str)
        end
        if obj_val !== nothing
            Printf.@printf("  %-14s = %.8g\n", "objective", obj_val)
        end
    end
    return res
end

"""
    solve!(backend::AbstractBackend, m::Model; mode=nothing, task=nothing, tspan=(0.0, 10.0), dt=0.1, disp=false) -> SolveResult
    solve!(m::Model; backend=nothing, mode=nothing, task=nothing, tspan=(0.0, 10.0), dt=0.1, disp=false) -> SolveResult

核心多重分发求解入口：
- 指定 `LocalBackend()` 在本地毫秒级求解；
- 指定 `RemoteBackend(...)` 通过 `/v1/jobs` 协议在远端集群求解；
- 求解完成后自动将标量值与动态轨迹写回各 `LuraVar`（支持 `value(x)` 与 `x.trajectory`）。
"""
function _validate_before_solve!(m::Model, actual_mode::Symbol, tspan::Tuple{Real,Real}, dt::Real)
    actual_mode in (:steady, :simulate, :optimize) ||
        throw(ArgumentError("不支持的求解模式 :$(actual_mode)。（修复建议：仅支持 mode=:steady、mode=:simulate 或 mode=:optimize。）"))
    isempty(m.vars) &&
        error("模型 \"$(m.name)\" 未声明任何变量（尚未定义任何变量），无法求解。（修复建议：请先使用 @variables 或 Var 注册至少一个变量。）")
    if isempty(m.eqs) && m.objective === nothing
        error("模型 \"$(m.name)\" 未声明任何方程或目标函数（没有任何方程），无法求解。（修复建议：请先使用 @equations、@constraint 或 @objective 添加约束。）")
    end
    if actual_mode == :optimize && m.objective === nothing
        error("模型 \"$(m.name)\" 以优化模式 (:optimize) 求解但未设置目标函数。（修复建议：请先使用 @objective 或 Objective! 声明目标函数。）")
    end
    for p in m.params
        isfinite(p.val) || throw(DomainError(p.val, "参数 \"$(p.name)\" 当前值为非有限数 ($(p.val))，拒绝送入内核求解。（修复建议：请确保所有参数均为有限实数。）"))
    end
    for v in m.vars
        isfinite(v.init) || throw(DomainError(v.init, "变量 \"$(v.name)\" 初值为非有限数 ($(v.init))，拒绝送入内核求解。（修复建议：请提供有限实数初值。）"))
        v.lb !== nothing && !isfinite(v.lb) && throw(DomainError(v.lb, "变量 \"$(v.name)\" 下界为非有限数 ($(v.lb))，拒绝送入内核求解。"))
        v.ub !== nothing && !isfinite(v.ub) && throw(DomainError(v.ub, "变量 \"$(v.name)\" 上界为非有限数 ($(v.ub))，拒绝送入内核求解。"))
        if v.lb !== nothing && v.ub !== nothing && v.lb > v.ub
            throw(ArgumentError("变量 \"$(v.name)\" 下界 ($(v.lb)) 大于上界 ($(v.ub))，拒绝送入内核求解。（修复建议：请保证 lb <= ub。）"))
        end
    end
    # 对符号 props(...) 中由常量/参数固定的物理输入执行求解前物理域护栏检查
    pcalls = LuraPropsCall[]
    for eq in m.eqs
        collect_props_calls!(pcalls, eq.lhs)
        collect_props_calls!(pcalls, eq.rhs)
    end
    m.objective !== nothing && collect_props_calls!(pcalls, m.objective[2])
    if !isempty(pcalls)
        known_vars = Set{String}(v.esml_name for v in m.vars)
        param_env = Dict{String,Float64}(p.esml_name => unit_to_si(p.val, p.unit) for p in m.params)
        empty_d = Dict{String,Float64}()
        for pc in pcalls
            v1_vars = Set{String}()
            v2_vars = Set{String}()
            collect_vars!(v1_vars, pc.arg1, known_vars)
            collect_vars!(v2_vars, pc.arg2, known_vars)
            dom = _FLUID_DOMAINS[pc.fluid]
            if isempty(v1_vars)
                T_val = eval_node(pc.arg1, param_env, empty_d)
                (isfinite(T_val) && T_val > 0.0) || throw(DomainError(T_val, "符号物性调用 $(display_expr(pc)) 的温度 T=$(T_val) K 必须为正有限实数。"))
                if T_val < dom.T_triple
                    throw(DomainError(T_val, "符号物性调用 $(display_expr(pc)) 的工质 $(pc.fluid) 温度 T=$(T_val) K 低于三相点 ($(dom.T_triple) K)，物性在固相/极低温区会发散。（修复建议：请保持 T >= $(dom.T_triple) K。）"))
                end
                if T_val > dom.T_max
                    throw(DomainError(T_val, "符号物性调用 $(display_expr(pc)) 的工质 $(pc.fluid) 温度 T=$(T_val) K 超出参考物性上限 ($(dom.T_max) K)。（修复建议：请将温度控制在 [$(dom.T_triple), $(dom.T_max)] K 内。）"))
                end
                if pc.mode === :tx && T_val >= dom.T_crit
                    throw(DomainError(T_val, "符号物性调用 $(display_expr(pc)) 的两相温度 T=$(T_val) K 达到或超过临界温度 ($(dom.T_crit) K)。"))
                end
                if pc.mode === :tp && pc.prop == "psat" && T_val >= dom.T_crit
                    throw(DomainError(T_val, "符号物性调用 $(display_expr(pc)) 的温度 T=$(T_val) K 达到或超过临界温度 ($(dom.T_crit) K)，不存在饱和蒸汽压。"))
                end
            end
            if isempty(v2_vars)
                v2_val = eval_node(pc.arg2, param_env, empty_d)
                if pc.mode === :tp
                    (isfinite(v2_val) && v2_val > 0.0) || throw(DomainError(v2_val, "符号物性调用 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 必须为正有限实数。"))
                    if v2_val < dom.p_min
                        throw(DomainError(v2_val, "符号物性调用 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 低于参考物性有效低压下限 ($(dom.p_min) Pa)。"))
                    end
                    if v2_val > dom.p_max
                        throw(DomainError(v2_val, "符号物性调用 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 超出参考物性上限 ($(dom.p_max / 1e6) MPa)。"))
                    end
                    if pc.prop == "tsat" && v2_val >= dom.p_crit
                        throw(DomainError(v2_val, "符号物性调用 $(display_expr(pc)) 的压力 p=$(v2_val) Pa 达到或超过临界压力 ($(dom.p_crit / 1e6) MPa)，不存在饱和温度。"))
                    end
                else
                    (isfinite(v2_val) && 0.0 <= v2_val <= 1.0) || throw(DomainError(v2_val, "符号物性调用 $(display_expr(pc)) 的干度 x=$(v2_val) 必须在 [0, 1] 区间内。"))
                end
            end
        end
    end
    if actual_mode == :simulate
        t0, t1 = Float64(tspan[1]), Float64(tspan[2])
        (isfinite(t0) && isfinite(t1) && t1 >= t0) ||
            throw(ArgumentError("动态仿真时间区间 tspan=($(t0), $(t1)) 不合法，起止时间必须为有限实数且终点不能小于起点。（修复建议：请传入合法区间，例如 tspan=(0.0, 10.0)。）"))
        dt_f = Float64(dt)
        (isfinite(dt_f) && dt_f > 0.0) ||
            throw(ArgumentError("动态仿真步长 dt=$(dt) 必须为正有限实数。（修复建议：请传入正步长，例如 dt=0.1。）"))
    end
    return nothing
end

function solve!(
    backend::AbstractBackend,
    m::Model;
    mode::Union{Nothing,Symbol}=nothing,
    task::Union{Nothing,AbstractString,Symbol,LuraTask}=nothing,
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
    disp::Bool=false,
)::SolveResult
    if task isa LuraTask
        return run_task!(backend, m, task; disp=disp)
    elseif task isa AbstractString || task isa Symbol
        return run_task!(backend, m, String(task); disp=disp)
    end

    actual_mode = mode === nothing ? _infer_mode(m) : mode
    _validate_before_solve!(m, actual_mode, tspan, dt)
    esml_src = to_esml(m; mode=actual_mode, tspan=tspan, dt=dt)
    active_obs = (!isempty(m.tasks) && mode === nothing) ? m.tasks[1].observables : nothing
    default_task = actual_mode == :simulate ? "lura_simulate" : (actual_mode == :optimize ? "lura_optimize" : "lura_steady")
    t_start = time_ns()
    raw = run_source(backend, esml_src; task=default_task)
    elapsed_ms = (time_ns() - t_start) / 1e6
    return _apply_solution!(m, raw, actual_mode, backend, default_task, elapsed_ms; disp=disp, active_obs=active_obs)
end

function solve!(
    m::Model;
    backend::Union{Nothing,AbstractBackend}=nothing,
    mode::Union{Nothing,Symbol}=nothing,
    task::Union{Nothing,AbstractString,Symbol,LuraTask}=nothing,
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
    disp::Bool=false,
)::SolveResult
    b = backend === nothing ? m.backend : backend
    return solve!(b, m; mode=mode, task=task, tspan=tspan, dt=dt, disp=disp)
end

"""
    run_task!(backend::AbstractBackend, m::Model, task::LuraTask; disp=false) -> SolveResult
    run_task!(backend::AbstractBackend, m::Model, task_name::AbstractString; disp=false) -> SolveResult
    run_task!(m::Model, task; backend=nothing, disp=false) -> SolveResult

按显式任务定义执行指定任务（支持同一模型注册多个 `LuraTask` 并分别运行）。
"""
function run_task!(backend::AbstractBackend, m::Model, task::LuraTask; disp::Bool=false)::SolveResult
    _validate_before_solve!(m, task.kind, task.tspan, task.dt)
    esml_src = to_esml(m; mode=task.kind, tspan=task.tspan, dt=task.dt, active_task=task)
    # 与 to_esml 的任务发射顺序保持一致：active_task 始终首位，直接获取去重后的首个标识
    esml_task_ident = _sanitize_esml_ident(task.name; fallback="lura_task")
    t_start = time_ns()
    raw = run_source(backend, esml_src; task=esml_task_ident)
    elapsed_ms = (time_ns() - t_start) / 1e6
    return _apply_solution!(m, raw, task.kind, backend, task.name, elapsed_ms; disp=disp, active_obs=task.observables)
end

function run_task!(backend::AbstractBackend, m::Model, task_name::Union{AbstractString,Symbol}; disp::Bool=false)::SolveResult
    tn = String(task_name)
    idx = findfirst(t -> t.name == tn, m.tasks)
    idx === nothing && error("模型 \"$(m.name)\" 中未注册名为 \"$(tn)\" 的任务（已有任务：$(join([t.name for t in m.tasks], ", "))）。（修复建议：请先使用 add_task!(m, ...) 或 @add_task 注册该任务。）")
    return run_task!(backend, m, m.tasks[idx]; disp=disp)
end

function run_task!(m::Model, task::Union{LuraTask,AbstractString,Symbol}; backend::Union{Nothing,AbstractBackend}=nothing, disp::Bool=false)::SolveResult
    b = backend === nothing ? m.backend : backend
    return run_task!(b, m, task; disp=disp)
end
