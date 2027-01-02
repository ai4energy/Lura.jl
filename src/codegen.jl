# AST 多重分发代码生成（ESML-T v3.0 & XML）、表达式求值与变量依赖分析

# ---------------------------------------------------------------------------
# 多重分发：AST -> ESML-T 源码表达式
# ---------------------------------------------------------------------------

emit_esml(c::LuraConst) = string(c.val)
emit_esml(p::LuraParam) = p.esml_name
emit_esml(v::LuraVar) = v.esml_name
emit_esml(r::LuraRawExpr) = r.code
emit_esml(w::LuraNode) = emit_esml(w.node)

function emit_esml(u::LuraUnary)::String
    arg_s = emit_esml(u.arg)
    u.op === :- && return "(-$(arg_s))"
    u.op === :der && return "der($(arg_s))"
    return "$(u.op)($(arg_s))"
end

function emit_esml(b::LuraBinary)::String
    ls = emit_esml(b.lhs)
    rs = emit_esml(b.rhs)
    if b.op === :min || b.op === :max
        return "$(b.op)($(ls), $(rs))"
    end
    return "($(ls) $(b.op) $(rs))"
end

function emit_esml(p::LuraPropsCall)::String
    prefix = p.mode === :tp ? "props.tp" : "props.tx"
    return "$(prefix)_$(p.fluid)_$(p.prop)($(emit_esml(p.arg1)), $(emit_esml(p.arg2)))"
end

# ---------------------------------------------------------------------------
# 多重分发：AST -> 用户可读数学展示（保留 Unicode 与向量下标）
# ---------------------------------------------------------------------------

display_expr(c::LuraConst) = string(c.val)
display_expr(p::LuraParam) = p.name
display_expr(v::LuraVar) = v.name
display_expr(r::LuraRawExpr) = r.code
display_expr(w::LuraNode) = display_expr(w.node)

function display_expr(u::LuraUnary)::String
    arg_s = display_expr(u.arg)
    u.op === :- && return "(-$(arg_s))"
    u.op === :der && return "D($(arg_s))"
    return "$(u.op)($(arg_s))"
end

function display_expr(b::LuraBinary)::String
    ls = display_expr(b.lhs)
    rs = display_expr(b.rhs)
    if b.op === :min || b.op === :max
        return "$(b.op)($(ls), $(rs))"
    end
    return "($(ls) $(b.op) $(rs))"
end

function display_expr(p::LuraPropsCall)::String
    kw2 = p.mode === :tp ? "p" : "x"
    return "props(\"$(p.prop)\", \"$(p.fluid)\"; T=$(display_expr(p.arg1)), $(kw2)=$(display_expr(p.arg2)))"
end

# ---------------------------------------------------------------------------
# 多重分发：导数检测、变量收集与物性调用收集
# ---------------------------------------------------------------------------

has_derivative(::LuraConst) = false
has_derivative(::LuraParam) = false
has_derivative(::LuraVar) = false
has_derivative(w::LuraNode) = has_derivative(w.node)
has_derivative(u::LuraUnary) = u.op === :der || has_derivative(u.arg)
has_derivative(b::LuraBinary) = has_derivative(b.lhs) || has_derivative(b.rhs)
has_derivative(p::LuraPropsCall) = has_derivative(p.arg1) || has_derivative(p.arg2)
has_derivative(r::LuraRawExpr) = occursin(r"\bder\s*\(", r.code)

collect_vars!(::Set{String}, ::LuraConst, ::Set{String}) = nothing
collect_vars!(::Set{String}, ::LuraParam, ::Set{String}) = nothing
collect_vars!(out::Set{String}, v::LuraVar, ::Set{String}) = (push!(out, v.esml_name); nothing)
collect_vars!(out::Set{String}, w::LuraNode, known::Set{String}) = collect_vars!(out, w.node, known)
collect_vars!(out::Set{String}, u::LuraUnary, known::Set{String}) = collect_vars!(out, u.arg, known)
function collect_vars!(out::Set{String}, b::LuraBinary, known::Set{String})
    collect_vars!(out, b.lhs, known)
    collect_vars!(out, b.rhs, known)
    return nothing
end
function collect_vars!(out::Set{String}, p::LuraPropsCall, known::Set{String})
    collect_vars!(out, p.arg1, known)
    collect_vars!(out, p.arg2, known)
    return nothing
end
function collect_vars!(out::Set{String}, r::LuraRawExpr, known::Set{String})
    for m in eachmatch(r"[A-Za-z_][A-Za-z0-9_]*", r.code)
        tok = m.match
        tok in known && push!(out, tok)
    end
    return nothing
end

collect_props_calls!(::Vector{LuraPropsCall}, ::LuraConst) = nothing
collect_props_calls!(::Vector{LuraPropsCall}, ::LuraParam) = nothing
collect_props_calls!(::Vector{LuraPropsCall}, ::LuraVar) = nothing
collect_props_calls!(out::Vector{LuraPropsCall}, w::LuraNode) = collect_props_calls!(out, w.node)

function _collect_props_from_julia_ast!(out::Vector{LuraPropsCall}, ex)
    ex isa Expr || return nothing
    if ex.head == :call && length(ex.args) == 3
        fn = ex.args[1]
        if fn isa Expr && fn.head == :. && fn.args[1] === :props
            fname = string(fn.args[2] isa QuoteNode ? fn.args[2].value : fn.args[2])
            m = match(r"^(tp|tx)_([a-z0-9]+)_([a-z_]+)$", fname)
            if m !== nothing
                mode = m.captures[1] == "tp" ? :tp : :tx
                fluid = String(m.captures[2])
                prop = String(m.captures[3])
                if haskey(_FLUID_DOMAINS, fluid)
                    a1 = ex.args[2] isa Real ? LuraConst(Float64(ex.args[2])) : LuraRawExpr(string(ex.args[2]))
                    a2 = ex.args[3] isa Real ? LuraConst(Float64(ex.args[3])) : LuraRawExpr(string(ex.args[3]))
                    push!(out, LuraPropsCall(mode, prop, fluid, a1, a2))
                end
            end
        end
    end
    for arg in ex.args
        _collect_props_from_julia_ast!(out, arg)
    end
    return nothing
end

function collect_props_calls!(out::Vector{LuraPropsCall}, r::LuraRawExpr)
    ex = try
        Meta.parse(r.code)
    catch
        return nothing
    end
    _collect_props_from_julia_ast!(out, ex)
    return nothing
end
collect_props_calls!(out::Vector{LuraPropsCall}, u::LuraUnary) = collect_props_calls!(out, u.arg)
function collect_props_calls!(out::Vector{LuraPropsCall}, b::LuraBinary)
    collect_props_calls!(out, b.lhs)
    collect_props_calls!(out, b.rhs)
    return nothing
end
function collect_props_calls!(out::Vector{LuraPropsCall}, p::LuraPropsCall)
    push!(out, p)
    collect_props_calls!(out, p.arg1)
    collect_props_calls!(out, p.arg2)
    return nothing
end

# ---------------------------------------------------------------------------
# 多重分发：AST 精确数值求值（按 SI 基准单位求值以匹配内核量纲计算）
# ---------------------------------------------------------------------------

eval_node(c::LuraConst, ::Dict{String,Float64}, ::Dict{String,Float64}) = c.val
eval_node(p::LuraParam, env::Dict{String,Float64}, ::Dict{String,Float64}) = get(env, p.esml_name, unit_to_si(p.val, p.unit))
eval_node(v::LuraVar, env::Dict{String,Float64}, ::Dict{String,Float64}) = get(env, v.esml_name, unit_to_si(v.val, v.unit))
eval_node(w::LuraNode, env::Dict{String,Float64}, derivs::Dict{String,Float64}) = eval_node(w.node, env, derivs)

function eval_node(u::LuraUnary, env::Dict{String,Float64}, derivs::Dict{String,Float64})::Float64
    if u.op === :der
        if u.arg isa LuraVar
            return get(derivs, u.arg.esml_name, NaN)
        end
        return NaN
    end
    x = eval_node(u.arg, env, derivs)
    u.op === :- && return -x
    u.op === :sin && return sin(x)
    u.op === :cos && return cos(x)
    u.op === :tan && return tan(x)
    u.op === :exp && return exp(x)
    u.op === :log && return log(x)
    u.op === :sqrt && return sqrt(x)
    u.op === :abs && return abs(x)
    return NaN
end

function eval_node(b::LuraBinary, env::Dict{String,Float64}, derivs::Dict{String,Float64})::Float64
    l = eval_node(b.lhs, env, derivs)
    r = eval_node(b.rhs, env, derivs)
    b.op === :+ && return l + r
    b.op === :- && return l - r
    b.op === :* && return l * r
    b.op === :/ && return l / r
    b.op === :^ && return l ^ r
    b.op === :min && return min(l, r)
    b.op === :max && return max(l, r)
    return NaN
end

function eval_node(p::LuraPropsCall, env::Dict{String,Float64}, derivs::Dict{String,Float64})::Float64
    v1 = eval_node(p.arg1, env, derivs)
    v2 = eval_node(p.arg2, env, derivs)
    if p.mode === :tp
        return props(p.prop, p.fluid; T=v1, p=v2)
    else
        return props(p.prop, p.fluid; T=v1, x=v2)
    end
end

function _eval_julia_ast(ex, env::Dict{String,Float64}, derivs::Dict{String,Float64})::Float64
    ex isa Real && return Float64(ex)
    if ex isa Symbol
        return get(env, String(ex), NaN)
    elseif ex isa Expr && ex.head == :call
        fn = ex.args[1]
        if fn === :der && length(ex.args) == 2 && ex.args[2] isa Symbol
            return get(derivs, String(ex.args[2]), NaN)
        elseif fn isa Expr && fn.head == :. && fn.args[1] === :props && length(ex.args) == 3
            fname = string(fn.args[2] isa QuoteNode ? fn.args[2].value : fn.args[2])
            m = match(r"^(tp|tx)_([a-z0-9]+)_([a-z_]+)$", fname)
            if m !== nothing
                v1 = _eval_julia_ast(ex.args[2], env, derivs)
                v2 = _eval_julia_ast(ex.args[3], env, derivs)
                return m.captures[1] == "tp" ? props(m.captures[3], m.captures[2]; T=v1, p=v2) : props(m.captures[3], m.captures[2]; T=v1, x=v2)
            end
        end
        vals = Float64[_eval_julia_ast(a, env, derivs) for a in ex.args[2:end]]
        length(vals) == 1 && begin
            x = vals[1]
            fn === :- && return -x
            fn === :+ && return x
            fn === :sin && return sin(x)
            fn === :cos && return cos(x)
            fn === :tan && return tan(x)
            fn === :exp && return exp(x)
            (fn === :log || fn === :ln) && return log(x)
            fn === :sqrt && return sqrt(x)
            fn === :abs && return abs(x)
        end
        if fn === :+
            return sum(vals)
        elseif fn === :*
            return prod(vals)
        elseif length(vals) == 2
            a, b = vals[1], vals[2]
            fn === :- && return a - b
            fn === :/ && return a / b
            fn === :^ && return a ^ b
            fn === :min && return min(a, b)
            fn === :max && return max(a, b)
        end
    end
    return NaN
end

function eval_node(r::LuraRawExpr, env::Dict{String,Float64}, derivs::Dict{String,Float64})::Float64
    ex = try
        Meta.parse(r.code)
    catch
        return NaN
    end
    return _eval_julia_ast(ex, env, derivs)
end

# ---------------------------------------------------------------------------
# ESML-T v3.0 与标准 XML 生成
# ---------------------------------------------------------------------------

function _infer_mode(m::Model)::Symbol
    m.objective !== nothing && return :optimize
    for eq in m.eqs
        if has_derivative(eq.lhs) || has_derivative(eq.rhs)
            return :simulate
        end
    end
    return :steady
end

function _alloc_local_symbol(used::Set{String}, base::String)::String
    cand = base
    idx = 1
    while cand in used
        idx += 1
        cand = "$(base)_$(idx)"
    end
    push!(used, cand)
    return cand
end

function _task_esml_idents(tasks::Vector{LuraTask})::Vector{String}
    used = Set{String}()
    out = Vector{String}(undef, length(tasks))
    for (i, t) in enumerate(tasks)
        base = _sanitize_esml_ident(t.name; fallback="lura_task")
        out[i] = _alloc_local_symbol(used, base)
    end
    return out
end

function _write_task_block(io::IO, m::Model, task::LuraTask, obj_name::Union{Nothing,String}, t_ident::String)
    if task.kind == :simulate
        println(io, "task $(t_ident) : simulate (system=S) {")
        println(io, "  tspan $(task.tspan[1]) s .. $(task.tspan[2]) s")
    elseif task.kind == :optimize
        println(io, "task $(t_ident) : optimize (system=S) {")
        obj_name !== nothing && println(io, "  select m.$(obj_name)")
    else
        println(io, "task $(t_ident) : steady (system=S) {")
    end

    obs_set = isempty(task.observables) ? nothing : Set{String}(task.observables)
    for v in m.vars
        if obs_set !== nothing && !(v.name in obs_set || v.esml_name in obs_set || ("m." * v.esml_name) in obs_set)
            continue
        end
        _, emitted_u = infer_esml_type(v.unit; explicit=v.esml_type)
        u_str = emitted_u === nothing ? "" : " [$(emitted_u)]"
        println(io, "  obs m.$(v.esml_name)$(u_str)")
    end
    println(io, "}")
end

"""
为 `:optimize` 模式执行结构化二部图最大匹配（缩减空间优化 / Reduced-Space NLP）：
将等式约束 `eq` 匹配到对应的状态变量 `var`（由内核内层 Newton-Raphson 精确求解至 1e-12 残差），
其余独立自由度变量声明为 `decision var`；优先将无界显式定义变量（如 `η = expr`）选为状态变量。
返回 `(state_vars::Set{String}, matched_eq_indices::Set{Int})`。
"""
function _match_opt_state_vars(m::Model)::Tuple{Set{String},Set{Int}}
    n_vars = length(m.vars)
    n_vars <= 1 && return (Set{String}(), Set{Int}())

    var_index = Dict{String,Int}(v.esml_name => i for (i, v) in enumerate(m.vars))
    known_vars = Set{String}(keys(var_index))

    eq_indices = Int[]
    adj = Dict{Int,Vector{Int}}()
    for (ei, eq) in enumerate(m.eqs)
        eq.op == "=" || continue
        vset = Set{String}()
        collect_vars!(vset, eq.lhs, known_vars)
        collect_vars!(vset, eq.rhs, known_vars)
        isempty(vset) && continue
        push!(eq_indices, ei)

        explicit_lhs = (eq.lhs isa LuraVar && eq.lhs.lb === nothing && eq.lhs.ub === nothing) ? eq.lhs.esml_name : ""
        explicit_rhs = (eq.rhs isa LuraVar && eq.rhs.lb === nothing && eq.rhs.ub === nothing) ? eq.rhs.esml_name : ""
        cands = Int[var_index[nm] for nm in vset]
        sort!(cands; by = vi -> begin
            v = m.vars[vi]
            if v.esml_name == explicit_lhs || v.esml_name == explicit_rhs
                return (0, 0.0, vi)
            elseif v.lb === nothing && v.ub === nothing
                return (1, 0.0, vi)
            else
                # 有界变量优先选范围更宽者作消元状态变量，让紧约束变量优先保留为 decision var
                span = (v.lb !== nothing && v.ub !== nothing) ? -(v.ub - v.lb) : -Inf
                return (2, span, -vi)
            end
        end)
        adj[ei] = cands
    end

    isempty(eq_indices) && return (Set{String}(), Set{Int}())
    sort!(eq_indices; by = ei -> (length(adj[ei]), ei))

    match_var_to_eq = Dict{Int,Int}()
    function _augment(ei::Int, visited::Set{Int})::Bool
        for vi in adj[ei]
            vi in visited && continue
            push!(visited, vi)
            if !haskey(match_var_to_eq, vi) || _augment(match_var_to_eq[vi], visited)
                match_var_to_eq[vi] = ei
                return true
            end
        end
        return false
    end

    max_state = n_vars - 1
    for ei in eq_indices
        length(match_var_to_eq) >= max_state && break
        _augment(ei, Set{Int}())
    end

    state_vars = Set{String}(m.vars[vi].esml_name for vi in keys(match_var_to_eq))
    matched_eqs = Set{Int}(values(match_var_to_eq))
    return (state_vars, matched_eqs)
end

"""
    to_esml(m::Model; mode=nothing, tspan=(0.0, 10.0), dt=0.1, active_task=nothing) -> String

将 Julia 模型导出为标准 ESML-T v3.0 紧凑文本（含自动单位量纲推导、Unicode 标识符安全映射、零撞名目标发射与显式多任务块）。
"""
function to_esml(
    m::Model;
    mode::Union{Nothing,Symbol}=nothing,
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
    active_task::Union{Nothing,LuraTask}=nothing,
)::String
    actual_mode = active_task !== nothing ? active_task.kind : (mode === nothing ? _infer_mode(m) : mode)
    doc_name = _sanitize_esml_ident(m.name; fallback="LuraModel")
    model_name = "$(doc_name)Model"

    tasks_to_emit = LuraTask[]
    if active_task !== nothing
        push!(tasks_to_emit, active_task)
        for t in m.tasks
            # 执行非优化任务时，避免混入其他 :optimize 任务导致 eq 被错误降级为 con
            if t.name != active_task.name && (active_task.kind == :optimize || t.kind != :optimize)
                push!(tasks_to_emit, t)
            end
        end
    elseif !isempty(m.tasks) && mode === nothing
        append!(tasks_to_emit, m.tasks)
    else
        default_name = actual_mode == :simulate ? "lura_simulate" : (actual_mode == :optimize ? "lura_optimize" : "lura_steady")
        push!(tasks_to_emit, LuraTask(default_name, actual_mode; tspan=tspan, dt=dt))
    end

    any_opt = active_task !== nothing ? (active_task.kind == :optimize) : (actual_mode == :optimize || any(t -> t.kind == :optimize, tasks_to_emit))
    state_vars, matched_eqs = any_opt ? _match_opt_state_vars(m) : (Set{String}(), Set{Int}())
    has_obj = m.objective !== nothing

    used_syms = Set{String}()
    for p in m.params
        push!(used_syms, p.esml_name)
    end
    for v in m.vars
        push!(used_syms, v.esml_name)
    end

    io = IOBuffer()
    println(io, "esml $(doc_name) version \"3.0.1\"")
    println(io)

    # 收集并按需声明自定义 ESML 量纲类型（如 Frequency / VolumeFlow / SpecificHeat）
    needed_custom_types = Set{String}()
    for p in m.params
        ty, _ = infer_esml_type(p.unit; explicit=p.esml_type)
        haskey(_CUSTOM_ESML_TYPE_BASE, ty) && push!(needed_custom_types, ty)
    end
    for v in m.vars
        ty, _ = infer_esml_type(v.unit; explicit=v.esml_type)
        haskey(_CUSTOM_ESML_TYPE_BASE, ty) && push!(needed_custom_types, ty)
    end
    if !isempty(needed_custom_types)
        for ty in sort!(collect(needed_custom_types))
            println(io, "type $(ty) [$(_CUSTOM_ESML_TYPE_BASE[ty])]")
        end
        println(io)
    end

    # 为 Unicode / 含特殊符号的标识符写入轻量还原注释，支持 to_xml -> load_xml 无损回环保留原名
    has_meta_names = false
    for p in m.params
        if p.name != p.esml_name
            println(io, "// @lura-name $(p.esml_name) = $(p.name)")
            has_meta_names = true
        end
    end
    for v in m.vars
        if v.name != v.esml_name
            println(io, "// @lura-name $(v.esml_name) = $(v.name)")
            has_meta_names = true
        end
    end
    has_meta_names && println(io)

    println(io, "model $(model_name) {")

    for p in m.params
        ty, emitted_u = infer_esml_type(p.unit; explicit=p.esml_type)
        u_str = emitted_u === nothing ? "" : " [$(emitted_u)]"
        println(io, "  param $(p.esml_name) : $(ty)$(u_str) = $(p.val)")
    end

    for v in m.vars
        ty, emitted_u = infer_esml_type(v.unit; explicit=v.esml_type)
        u_str = emitted_u === nothing ? "" : " [$(emitted_u)]"
        prefix = (any_opt && !(v.esml_name in state_vars)) ? "decision var" : "var"
        println(io, "  $(prefix) $(v.esml_name) : $(ty)$(u_str) init $(v.init)")
    end

    # 为变量上下界生成 ESML 约束（防前导下划线拼出双下划线 ESML-P005；
    # 对缩减空间优化中的状态变量 `var`，以一般不等式形式发射确保外层优化器严格执行活跃边界）
    function _bound_ident(prefix::String, esml_nm::String)::String
        tail = lstrip(esml_nm, '_')
        isempty(tail) && (tail = "v")
        raw_id = replace("$(prefix)_$(tail)", r"_+" => "_")
        return _alloc_local_symbol(used_syms, raw_id)
    end

    for v in m.vars
        ty, emitted_u = infer_esml_type(v.unit; explicit=v.esml_type)
        is_opt_state = any_opt && (v.esml_name in state_vars)
        is_affine_u = emitted_u in ("degC", "Pag", "kPag")
        if v.lb !== nothing
            con_lb = _bound_ident("_lb", v.esml_name)
            if emitted_u !== nothing
                p_lb = _bound_ident("_lbv", v.esml_name)
                println(io, "  param $(p_lb) : $(ty) [$(emitted_u)] = $(v.lb)")
                if is_opt_state && !is_affine_u
                    println(io, "  con $(con_lb) : (1.0 * $(v.esml_name)) >= $(p_lb)")
                elseif is_opt_state && is_affine_u
                    z_ty, z_u = emitted_u == "degC" ? ("TemperatureDifference", "deltaK") : ("Pressure", "Pa")
                    p_z = _bound_ident("_lbz", v.esml_name)
                    println(io, "  param $(p_z) : $(z_ty) [$(z_u)] = 0.0")
                    println(io, "  con $(con_lb) : ($(v.esml_name) - $(p_lb)) >= $(p_z)")
                else
                    println(io, "  con $(con_lb) : $(v.esml_name) >= $(p_lb)")
                end
            else
                if is_opt_state
                    println(io, "  con $(con_lb) : ($(v.esml_name) - $(v.lb)) >= 0.0")
                else
                    println(io, "  con $(con_lb) : $(v.esml_name) >= $(v.lb)")
                end
            end
        end
        if v.ub !== nothing
            con_ub = _bound_ident("_ub", v.esml_name)
            if emitted_u !== nothing
                p_ub = _bound_ident("_ubv", v.esml_name)
                println(io, "  param $(p_ub) : $(ty) [$(emitted_u)] = $(v.ub)")
                if is_opt_state && !is_affine_u
                    println(io, "  con $(con_ub) : (1.0 * $(v.esml_name)) <= $(p_ub)")
                elseif is_opt_state && is_affine_u
                    z_ty, z_u = emitted_u == "degC" ? ("TemperatureDifference", "deltaK") : ("Pressure", "Pa")
                    p_z = _bound_ident("_ubz", v.esml_name)
                    println(io, "  param $(p_z) : $(z_ty) [$(z_u)] = 0.0")
                    println(io, "  con $(con_ub) : ($(v.esml_name) - $(p_ub)) <= $(p_z)")
                else
                    println(io, "  con $(con_ub) : $(v.esml_name) <= $(p_ub)")
                end
            else
                if is_opt_state
                    println(io, "  con $(con_ub) : ($(v.esml_name) - $(v.ub)) <= 0.0")
                else
                    println(io, "  con $(con_ub) : $(v.esml_name) <= $(v.ub)")
                end
            end
        end
    end

    known_var_set = Set{String}(v.esml_name for v in m.vars)
    for (i, eq) in enumerate(m.eqs)
        kw = if eq.op != "="
            "con"
        elseif any_opt && !(i in matched_eqs)
            "con"
        else
            "eq"
        end
        raw_en = eq.name === nothing ? "e$(i)" : _sanitize_esml_ident(eq.name; fallback="e$(i)")
        ename = _alloc_local_symbol(used_syms, raw_en)
        # 在 :optimize 模式下，防止内核把变量耦合不等式（如 `x <= y`、`x >= 2*y`、`2*x <= y`）误判为固定箱式边界 `x <= y.init`
        emitted_coupling = false
        if any_opt && eq.op != "=" && (eq.lhs isa LuraVar || eq.rhs isa LuraVar)
            lvars = Set{String}()
            rvars = Set{String}()
            collect_vars!(lvars, eq.lhs, known_var_set)
            collect_vars!(rvars, eq.rhs, known_var_set)
            if !isempty(lvars) && !isempty(rvars)
                ref_v = eq.lhs isa LuraVar ? eq.lhs : eq.rhs
                v_ty, v_u = infer_esml_type(ref_v.unit; explicit=ref_v.esml_type)
                if v_u === nothing
                    println(io, "  $(kw) $(ename) : ($(emit_esml(eq.lhs)) - $(emit_esml(eq.rhs))) $(eq.op) 0.0")
                else
                    z_ty, z_u = if v_u == "degC"
                        ("TemperatureDifference", "deltaK")
                    elseif v_u in ("Pag", "kPag")
                        ("Pressure", "Pa")
                    else
                        (v_ty, v_u)
                    end
                    pz = _bound_ident("_cz", ename)
                    println(io, "  param $(pz) : $(z_ty) [$(z_u)] = 0.0")
                    println(io, "  $(kw) $(ename) : ($(emit_esml(eq.lhs)) - $(emit_esml(eq.rhs))) $(eq.op) $(pz)")
                end
                emitted_coupling = true
            end
        end
        if !emitted_coupling
            println(io, "  $(kw) $(ename) : $(emit_esml(eq.lhs)) $(eq.op) $(emit_esml(eq.rhs))")
        end
    end

    # 直接输出目标表达式：避免 obj_expr_1 变量撞名，并原生支持带物理单位变量目标（如 min p [MPa]）
    obj_name = nothing
    if has_obj
        sense, obj_node = m.objective
        kw = sense == :max ? "max" : "min"
        obj_name = _alloc_local_symbol(used_syms, "obj1")
        println(io, "  obj $(kw) $(obj_name) : $(emit_esml(obj_node))")
    end

    println(io, "}")
    println(io)
    println(io, "system S {")
    println(io, "  inst m : $(model_name)")
    println(io, "}")
    println(io)

    task_idents = _task_esml_idents(tasks_to_emit)
    for (idx, t) in enumerate(tasks_to_emit)
        idx > 1 && println(io)
        _write_task_block(io, m, t, obj_name, task_idents[idx])
    end

    return String(take!(io))
end

"""
    to_xml(m::Model; mode=nothing, tspan=(0.0, 10.0), dt=0.1, active_task=nothing) -> String

将 Julia 模型导出为符合 ESML v3 Canonical XSD 的标准 XML（严格包含 `xmlns="https://www.ai4energy.cn/esml/v3"`、`schema="esml/v3"`、`version="3.0.1"` 与 `<models>/<systems>/<tasks>` 容器层）。
"""
function to_xml(
    m::Model;
    mode::Union{Nothing,Symbol}=nothing,
    tspan::Tuple{Real,Real}=(0.0, 10.0),
    dt::Real=0.1,
    active_task::Union{Nothing,LuraTask}=nothing,
)::String
    return ffi_fmt(to_esml(m; mode=mode, tspan=tspan, dt=dt, active_task=active_task); to_xml=true)
end
