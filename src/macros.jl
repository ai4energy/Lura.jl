# 100% 卫生宏：@parameters / @variables / @variable / @expressions / @expression / @equations / @constraint / @objective / @add_task / @tasks
# 特性：
# - 全量采用 GlobalRef(@__MODULE__, ...)，在仅 `import Lura`（未 `using Lura`）的隔离模块中 100% 卫生可用
# - 函数体局部作用域零变量泄露、零 UndefVarError；非符号模型表达式（如 get_model()）严格单次求值
# - 原生支持 Unicode 工程符号（α, η, ρ, ΔT）、向量/多维矩阵（P[1:3]、G[1:2,1:2]）、命名轴容器（Q[devices]）与带名索引推导（x[i=1:3]）
# - 支持逗号与分号关键字语法、`for`/`if`/`elseif` 与推导式方程、顶层 `==`/`.==` 重写（释放 Base.== 布尔语义）及链式双边不等式约束

const _REF_PARAM = GlobalRef(@__MODULE__, :Param)
const _REF_PARAM_ARRAY = GlobalRef(@__MODULE__, :ParamArray)
const _REF_VAR = GlobalRef(@__MODULE__, :Var)
const _REF_VAR_ARRAY = GlobalRef(@__MODULE__, :VarArray)
const _REF_MAYBE_AXIS_ARRAY = GlobalRef(@__MODULE__, :_maybe_axis_array)
const _REF_BUILD_TYPED_DICT = GlobalRef(@__MODULE__, :_build_typed_dict)
const _REF_LURA_PARAM = GlobalRef(@__MODULE__, :LuraParam)
const _REF_LURA_VAR = GlobalRef(@__MODULE__, :LuraVar)
const _REF_ABSTRACT_NODE = GlobalRef(@__MODULE__, :AbstractLuraNode)
const _REF_AS_NODE = GlobalRef(@__MODULE__, :_as_node)
const _REF_EQ = GlobalRef(@__MODULE__, :Equation!)
const _REF_OBJ = GlobalRef(@__MODULE__, :Objective!)
const _REF_ADD_TASK = GlobalRef(@__MODULE__, :add_task!)
const _REF_LURA_TASK = GlobalRef(@__MODULE__, :LuraTask)

function _push_macro_kw!(kws::Vector{Pair{Symbol,Any}}, kw)
    if kw isa Expr && kw.head in (:(=), :kw) && kw.args[1] isa Symbol
        push!(kws, kw.args[1] => kw.args[2])
    else
        throw(ArgumentError(
            "无法解析宏关键字参数 `$(kw)`。" *
            "（修复建议：请使用 `键 = 值` 写法，例如 `start = 1.0` 或 `unit = \"K\"`。）"
        ))
    end
end

function _unpack_macro_args(macro_name::String, args::Tuple)
    semicolon_kws = Any[]
    rest = args
    if !isempty(args) && args[1] isa Expr && args[1].head == :parameters
        append!(semicolon_kws, args[1].args)
        rest = args[2:end]
    end
    length(rest) >= 2 || throw(ArgumentError(
        "$(macro_name) 参数不足。" *
        "（修复建议：第一个参数需为模型对象 `m`，第二个参数为声明体，例如 `$(macro_name) m x = 1.0`。）"
    ))
    return rest[1], rest[2], vcat(Any[rest[3:end]...], semicolon_kws)
end

# 拆分 Julia 右结合赋值-元组 AST 链：
#   `T_in = 300.0, unit = "K"` -> `(:(=), :T_in, 300.0)`, `[:unit => "K"]`
#   `0.0 <= x <= 10.0, start = 1.0, unit = "MW"` -> `(0.0 <= x <= 10.0)`, `[:start => 1.0, :unit => "MW"]`
#   `(0.0 <= x <= 10.0, start = 1.0)` -> `(0.0 <= x <= 10.0)`, `[:start => 1.0]`
function _split_item_and_kws(ex, extra_kws=Any[])
    # 块级/分号默认关键字在前，条目级关键字在后（条目级可自然覆盖块级默认配置）
    kws = Pair{Symbol,Any}[]
    for kw in extra_kws
        _push_macro_kw!(kws, kw)
    end
    core = ex

    if ex isa Expr && ex.head == :tuple && !isempty(ex.args)
        core = ex.args[1]
        for a in ex.args[2:end]
            _push_macro_kw!(kws, a)
        end
    elseif ex isa Expr && ex.head == :(=)
        segs = Any[]
        cur = ex
        while cur isa Expr && cur.head == :(=)
            push!(segs, cur.args[1])
            cur = cur.args[2]
        end
        push!(segs, cur)

        if length(segs) == 2 && !(segs[1] isa Expr && segs[1].head == :tuple)
            core = ex
        else
            first_seg = segs[1]
            pending_key = nothing
            if first_seg isa Expr && first_seg.head == :tuple && length(first_seg.args) == 2 && first_seg.args[2] isa Symbol
                core = first_seg.args[1]
                pending_key = first_seg.args[2]
            elseif segs[2] isa Expr && segs[2].head == :tuple && length(segs[2].args) == 2 && segs[2].args[2] isa Symbol
                core = Expr(:(=), first_seg, segs[2].args[1])
                pending_key = segs[2].args[2]
                segs = vcat(Any[first_seg], segs[3:end])
                for i in 2:length(segs)
                    seg = segs[i]
                    if i < length(segs) && seg isa Expr && seg.head == :tuple && length(seg.args) == 2 && seg.args[2] isa Symbol
                        push!(kws, pending_key => seg.args[1])
                        pending_key = seg.args[2]
                    else
                        push!(kws, pending_key => seg)
                        pending_key = nothing
                    end
                end
                return core, kws
            else
                core = ex
            end
            if pending_key !== nothing
                for i in 2:length(segs)
                    seg = segs[i]
                    if i < length(segs) && seg isa Expr && seg.head == :tuple && length(seg.args) == 2 && seg.args[2] isa Symbol
                        push!(kws, pending_key => seg.args[1])
                        pending_key = seg.args[2]
                    else
                        push!(kws, pending_key => seg)
                        pending_key = nothing
                    end
                end
            end
        end
    end

    return core, kws
end

# 解析声明目标：标量 `x` / 向量或矩阵 `P[1:3]`、`G[1:2, 1:2]`、`Q[devices]` / 带名索引推导 `x[i=1:3]` / 稀疏条件推导 `F[i=1:3, j=1:3; i != j]`
function _combine_filter_conds(conds::Vector{Any})
    length(conds) == 1 && return esc(conds[1])
    acc = esc(conds[1])
    for i in 2:length(conds)
        acc = Expr(:&&, acc, esc(conds[i]))
    end
    return acc
end

function _parse_target(target)
    if target isa Symbol
        return (:scalar, target, Any[], Any[], nothing)
    elseif target isa Expr && target.head == :typed_vcat && length(target.args) >= 3 && target.args[1] isa Symbol
        # Julia 对一维条件索引 `x[i=1:5; isodd(i)]` 解析为 `Expr(:typed_vcat, :x, :(i = 1:5), :(isodd(i)))`
        arr_sym = target.args[1]
        idx_arg = target.args[2]
        cond_args = Any[target.args[3:end]...]
        if idx_arg isa Expr && idx_arg.head in (:(=), :kw) && idx_arg.args[1] isa Symbol
            return (:sparse_comprehension, arr_sym, Any[idx_arg.args[2]], Any[idx_arg.args[1]], cond_args)
        end
    elseif target isa Expr && target.head == :ref && !isempty(target.args) && target.args[1] isa Symbol
        arr_sym = target.args[1]
        raw_args = target.args[2:end]
        isempty(raw_args) && throw(ArgumentError(
            "数组声明 `$(target)` 缺少索引范围。（修复建议：例如写成 `$(arr_sym)[1:3]`。）"
        ))
        conds = Any[]
        idx_args = Any[]
        for a in raw_args
            if a isa Expr && a.head == :parameters
                append!(conds, a.args)
            else
                push!(idx_args, a)
            end
        end
        isempty(idx_args) && throw(ArgumentError(
            "数组声明 `$(target)` 缺少索引范围。（修复建议：例如写成 `$(arr_sym)[i=1:3; i != 2]`。）"
        ))
        has_named = any(a -> a isa Expr && a.head in (:(=), :kw) && a.args[1] isa Symbol, idx_args)
        if !isempty(conds) || has_named
            idx_vars = Any[]
            idx_ranges = Any[]
            for (pos, a) in enumerate(idx_args)
                if a isa Expr && a.head in (:(=), :kw) && a.args[1] isa Symbol
                    push!(idx_vars, a.args[1])
                    push!(idx_ranges, a.args[2])
                else
                    push!(idx_vars, gensym("i$(pos)"))
                    push!(idx_ranges, a)
                end
            end
            kind = isempty(conds) ? :comprehension : :sparse_comprehension
            return (kind, arr_sym, idx_ranges, idx_vars, isempty(conds) ? nothing : conds)
        else
            return (:array, arr_sym, Any[idx_args...], Any[], nothing)
        end
    end
    return nothing
end

const _MACRO_DEFAULT = gensym("lura_macro_default")

@inline function _esc_or_default(expr, default_ast)
    return expr === _MACRO_DEFAULT ? default_ast : esc(expr)
end

function _build_sparse_dict_expr(m_ref, val_type_ref, ivars, ranges, conds, make_val_expr)
    m_inner = gensym("lura_model_inner")
    rtmps = [gensym("lura_ax$(k_i)") for k_i in 1:length(ranges)]
    rbindings = Any[Expr(:(=), m_inner, m_ref)]
    for (rt, r) in zip(rtmps, ranges)
        push!(rbindings, Expr(:(=), rt, esc(r)))
    end
    ks_sym = gensym("lura_fks")
    vs_sym = gensym("lura_fvs")
    key_expr = length(ivars) == 1 ? esc(ivars[1]) : Expr(:tuple, [esc(iv) for iv in ivars]...)
    val_expr = make_val_expr(m_inner)
    inner = Expr(:if, _combine_filter_conds(conds), Expr(:block,
        :($(GlobalRef(Base, :push!))($(ks_sym), $(key_expr))),
        :($(GlobalRef(Base, :push!))($(vs_sym), $(val_expr))),
    ))
    loop_ex = inner
    for k_i in length(ivars):-1:1
        loop_ex = Expr(:for, Expr(:(=), esc(ivars[k_i]), rtmps[k_i]), loop_ex)
    end
    body = Expr(:block,
        :($(ks_sym) = $(GlobalRef(Base, :Vector)){Any}()),
        :($(vs_sym) = $(GlobalRef(Base, :Vector)){$(val_type_ref)}()),
        loop_ex,
        :($(_REF_BUILD_TYPED_DICT)($(val_type_ref), $(ks_sym), $(vs_sym))),
    )
    return Expr(:let, Expr(:block, rbindings...), body)
end

function _parse_param_item(m_ref, ex, extra_kws=Any[])::Tuple{Symbol,Any}
    core, kws = _split_item_and_kws(ex, extra_kws)
    unit_expr = _MACRO_DEFAULT
    for (k, v) in kws
        if k == :unit
            unit_expr = v
        else
            throw(ArgumentError(
                "@parameters 不支持的关键字参数 `$(k)`。" *
                "（修复建议：@parameters 仅支持 `unit = \"...\"`，例如 `@parameters m T_in = 300.0, unit = \"K\"`。）"
            ))
        end
    end
    unit_ast = _esc_or_default(unit_expr, GlobalRef(Core, :nothing))

    if core isa Expr && core.head == :(=)
        target_info = _parse_target(core.args[1])
        val = core.args[2]
        if target_info !== nothing
            kind, nm, ranges, ivars, conds = target_info
            if kind == :scalar
                return (nm, :($(_REF_PARAM)($m_ref, $(esc(val)); name=$(String(nm)), unit=$unit_ast)))
            elseif kind == :array
                esc_ranges = [esc(r) for r in ranges]
                return (nm, :($(_REF_PARAM_ARRAY)($m_ref, $(esc_ranges...); name=$(String(nm)), val=$(esc(val)), unit=$unit_ast)))
            elseif kind == :sparse_comprehension
                idx_str_parts = Any[]
                for (k_i, iv) in enumerate(ivars)
                    k_i > 1 && push!(idx_str_parts, ",")
                    push!(idx_str_parts, esc(iv))
                end
                nm_expr = Expr(:call, GlobalRef(Base, :string), String(nm), "[", idx_str_parts..., "]")
                return (nm, _build_sparse_dict_expr(m_ref, _REF_LURA_PARAM, ivars, ranges, conds,
                    m_in -> :($(_REF_PARAM)($m_in, $(esc(val)); name=$nm_expr, unit=$unit_ast))))
            else # :comprehension（通过 m_inner 捕获外层模型引用，防止索引变量与模型同名时遮蔽）
                m_inner = gensym("lura_model_inner")
                rtmps = [gensym("lura_ax$(k_i)") for k_i in 1:length(ranges)]
                rbindings = Any[Expr(:(=), m_inner, m_ref)]
                for (rt, r) in zip(rtmps, ranges)
                    push!(rbindings, Expr(:(=), rt, esc(r)))
                end
                iters = [Expr(:(=), esc(iv), rt) for (iv, rt) in zip(ivars, rtmps)]
                idx_str_parts = Any[]
                for (k_i, iv) in enumerate(ivars)
                    k_i > 1 && push!(idx_str_parts, ",")
                    push!(idx_str_parts, esc(iv))
                end
                nm_expr = Expr(:call, GlobalRef(Base, :string), String(nm), "[", idx_str_parts..., "]")
                call_expr = :($(_REF_PARAM)($m_inner, $(esc(val)); name=$nm_expr, unit=$unit_ast))
                comp_expr = Expr(:comprehension, Expr(:generator, call_expr, iters...))
                wrapped = :($(_REF_MAYBE_AXIS_ARRAY)($comp_expr, $(Expr(:tuple, rtmps...))))
                return (nm, Expr(:let, Expr(:block, rbindings...), wrapped))
            end
        end
    end

    throw(ArgumentError(
        "@parameters 语法无法解析：`$(ex)`。" *
        "（修复建议：请使用 `名称 = 数值`（可选 `, unit = \"K\"`），或向量写法 `c[1:3] = [1.0, 2.0, 3.0]`。）"
    ))
end

"""
    @parameters m begin ... end
    @parameters m name = val, unit = "K"
    @parameters(m, name = val; unit = "K")

声明模型参数（100% 卫生宏：模型表达式严格单次求值，支持函数内调用、Unicode 标识符如 `α, η`、向量/矩阵与命名轴 `c[devices]` 及自动单位推导）。
"""
macro parameters(args...)
    m_sym, block, extra_kws = _unpack_macro_args("@parameters", args)
    items = (block isa Expr && block.head == :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]
    isempty(items) && return :nothing
    use_tmp = !(m_sym isa Symbol)
    m_tmp = use_tmp ? gensym("lura_model") : nothing
    m_ref = use_tmp ? m_tmp : esc(m_sym)
    parsed = Tuple{Symbol,Any}[_parse_param_item(m_ref, it, extra_kws) for it in items]
    if !use_tmp
        stmts = [:($(esc(nm)) = $rhs) for (nm, rhs) in parsed]
        return Expr(:block, stmts..., :nothing)
    end
    if length(parsed) == 1
        nm, rhs = parsed[1]
        return Expr(:block, :($(esc(nm)) = $(Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), rhs))), :nothing)
    end
    lhs_tuple = Expr(:tuple, [esc(nm) for (nm, _) in parsed]...)
    inner_stmts = [:($(esc(nm)) = $rhs) for (nm, rhs) in parsed]
    ret_tuple = Expr(:tuple, [esc(nm) for (nm, _) in parsed]...)
    let_expr = Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), Expr(:block, inner_stmts..., ret_tuple))
    return Expr(:block, Expr(:(=), lhs_tuple, let_expr), :nothing)
end

"""
    @parameter(m, name = val, kws...)

单参数/参数数组声明宏（与 `@parameters` 共享 100% 宏卫生、单次求值与单位语法，并返回注册对象）。
"""
macro parameter(args...)
    m_sym, expr, extra_kws = _unpack_macro_args("@parameter", args)
    if m_sym isa Symbol
        nm, rhs = _parse_param_item(esc(m_sym), expr, extra_kws)
        return :($(esc(nm)) = $rhs)
    end
    m_tmp = gensym("lura_model")
    nm, rhs = _parse_param_item(m_tmp, expr, extra_kws)
    return :($(esc(nm)) = $(Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), rhs)))
end

function _parse_var_item(m_ref, ex, extra_kws=Any[])::Tuple{Symbol,Any}
    core, kws = _split_item_and_kws(ex, extra_kws)
    init_expr = _MACRO_DEFAULT
    lb_expr = _MACRO_DEFAULT
    ub_expr = _MACRO_DEFAULT
    unit_expr = _MACRO_DEFAULT
    has_kw_init = false
    has_kw_lb = false
    has_kw_ub = false

    for (k, v) in kws
        if k == :start || k == :init
            init_expr = v
            has_kw_init = true
        elseif k == :lb
            lb_expr = v
            has_kw_lb = true
        elseif k == :ub
            ub_expr = v
            has_kw_ub = true
        elseif k == :unit
            unit_expr = v
        else
            throw(ArgumentError(
                "@variables 不支持的关键字参数 `$(k)`。" *
                "（修复建议：仅支持 `start` / `init`（初值）、`lb`（下界）、`ub`（上界）和 `unit`（单位）。）"
            ))
        end
    end

    target_info = nothing
    if (ti = _parse_target(core)) !== nothing
        target_info = ti
    elseif core isa Expr && core.head == :(=) && (ti = _parse_target(core.args[1])) !== nothing
        if has_kw_init
            throw(ArgumentError(
                "@variables 冲突的初值声明：`$(ex)` 同时使用了赋值初值 `=` 与关键字 `start`/`init`。" *
                "（修复建议：请仅保留其中一种初值写法，例如 `x = 1.0` 或 `x, start = 1.0`。）"
            ))
        end
        target_info = ti
        init_expr = core.args[2]
    elseif core isa Expr && core.head == :comparison && length(core.args) == 5
        op1, op2 = core.args[2], core.args[4]
        ti = _parse_target(core.args[3])
        if ti !== nothing && op1 in (:(<=), :≤) && op2 in (:(<=), :≤)
            (has_kw_lb || has_kw_ub) && throw(ArgumentError(
                "@variables 冲突的边界声明：`$(ex)` 已使用双边范围写法，不可同时指定关键字 `lb` 或 `ub`。" *
                "（修复建议：请仅使用范围写法 `lb <= x <= ub` 或仅使用关键字 `lb=..., ub=...`。）"
            ))
            lb_expr = core.args[1]
            target_info = ti
            ub_expr = core.args[5]
        elseif ti !== nothing && op1 in (:(>=), :≥) && op2 in (:(>=), :≥)
            (has_kw_lb || has_kw_ub) && throw(ArgumentError(
                "@variables 冲突的边界声明：`$(ex)` 已使用双边范围写法，不可同时指定关键字 `lb` 或 `ub`。" *
                "（修复建议：请仅使用范围写法 `ub >= x >= lb` 或仅使用关键字 `lb=..., ub=...`。）"
            ))
            ub_expr = core.args[1]
            target_info = ti
            lb_expr = core.args[5]
        else
            throw(ArgumentError(
                "@variables 不支持的双边范围写法：`$(core)`。" *
                "（修复建议：请写成 `下界 <= 变量 <= 上界`（如 `0.0 <= x <= 10.0`）或 `上界 >= 变量 >= 下界`。）"
            ))
        end
    elseif core isa Expr && core.head == :call && core.args[1] in (:(<=), :(>=), :≤, :≥)
        op, lhs, rhs = core.args[1], core.args[2], core.args[3]
        ti_l = _parse_target(lhs)
        ti_r = _parse_target(rhs)
        chosen_side = :none
        if ti_l !== nothing && ti_r === nothing
            chosen_side = :left
        elseif ti_l === nothing && ti_r !== nothing
            chosen_side = :right
        elseif ti_l !== nothing && ti_r !== nothing
            # 一侧为标量边界、另一侧为数组/推导式目标（如 `P_min <= P[1:3]` 或 `P[1:3] <= P_max`）时无歧义
            if ti_l[1] == :scalar && ti_r[1] != :scalar
                chosen_side = :right
            elseif ti_l[1] != :scalar && ti_r[1] == :scalar
                chosen_side = :left
            else
                throw(ArgumentError(
                    "@variables 单边符号不等式 `$(core)` 存在声明目标歧义（两侧均为合法标识符，无法在编译期区分哪一侧是待声明变量、哪一侧是外层边界常量，拒绝静默覆盖局部变量）。" *
                    "（修复建议：请改写为 `@variable(m, 变量名, lb=$(lhs))` / `@variable(m, 变量名, ub=$(rhs))`，或使用双边范围如 `$(lhs) <= 变量名 <= Inf`。）"
                ))
            end
        end

        if chosen_side === :left && op in (:(>=), :≥)
            has_kw_lb && throw(ArgumentError("@variables 冲突的下界声明：`$(ex)` 同时使用了 `>=` 与关键字 `lb`。"))
            target_info = ti_l
            lb_expr = rhs
        elseif chosen_side === :left && op in (:(<=), :≤)
            has_kw_ub && throw(ArgumentError("@variables 冲突的上界声明：`$(ex)` 同时使用了 `<=` 与关键字 `ub`。"))
            target_info = ti_l
            ub_expr = rhs
        elseif chosen_side === :right && op in (:(<=), :≤)
            has_kw_lb && throw(ArgumentError("@variables 冲突的下界声明：`$(ex)` 同时使用了 `<=` 与关键字 `lb`。"))
            target_info = ti_r
            lb_expr = lhs
        elseif chosen_side === :right && op in (:(>=), :≥)
            has_kw_ub && throw(ArgumentError("@variables 冲突的上界声明：`$(ex)` 同时使用了 `>=` 与关键字 `ub`。"))
            target_info = ti_r
            ub_expr = lhs
        else
            throw(ArgumentError(
                "@variables 不支持的单边范围写法：`$(core)`。" *
                "（修复建议：请写成 `x >= 0.0`、`0.0 <= x`、`x <= 10.0` 或 `0.0 <= P[1:3] <= 50.0`。）"
            ))
        end
    end

    if target_info === nothing
        throw(ArgumentError(
            "@variables 语法无法解析：`$(ex)`。" *
            "（修复建议：支持 `x = 1.0`、`0.0 <= x <= 10.0, start = 1.0`、`P[1:3] = 10.0` 或 `0.0 <= P[1:3] <= 50.0, unit = \"MW\"`。）"
        ))
    end

    init_ast = _esc_or_default(init_expr, 0.0)
    lb_ast = _esc_or_default(lb_expr, GlobalRef(Core, :nothing))
    ub_ast = _esc_or_default(ub_expr, GlobalRef(Core, :nothing))
    unit_ast = _esc_or_default(unit_expr, GlobalRef(Core, :nothing))

    kind, nm, ranges, ivars, conds = target_info
    if kind == :scalar
        return (nm, :($(_REF_VAR)($m_ref, $init_ast; name=$(String(nm)), lb=$lb_ast, ub=$ub_ast, unit=$unit_ast)))
    elseif kind == :array
        esc_ranges = [esc(r) for r in ranges]
        return (nm, :($(_REF_VAR_ARRAY)($m_ref, $(esc_ranges...); name=$(String(nm)), init=$init_ast, lb=$lb_ast, ub=$ub_ast, unit=$unit_ast)))
    elseif kind == :sparse_comprehension
        idx_str_parts = Any[]
        for (k_i, iv) in enumerate(ivars)
            k_i > 1 && push!(idx_str_parts, ",")
            push!(idx_str_parts, esc(iv))
        end
        nm_expr = Expr(:call, GlobalRef(Base, :string), String(nm), "[", idx_str_parts..., "]")
        return (nm, _build_sparse_dict_expr(m_ref, _REF_LURA_VAR, ivars, ranges, conds,
            m_in -> :($(_REF_VAR)($m_in, $init_ast; name=$nm_expr, lb=$lb_ast, ub=$ub_ast, unit=$unit_ast))))
    else # :comprehension（通过 m_inner 捕获外层模型引用，防止索引变量与模型同名时遮蔽）
        m_inner = gensym("lura_model_inner")
        rtmps = [gensym("lura_ax$(k_i)") for k_i in 1:length(ranges)]
        rbindings = Any[Expr(:(=), m_inner, m_ref)]
        for (rt, r) in zip(rtmps, ranges)
            push!(rbindings, Expr(:(=), rt, esc(r)))
        end
        iters = [Expr(:(=), esc(iv), rt) for (iv, rt) in zip(ivars, rtmps)]
        idx_str_parts = Any[]
        for (k_i, iv) in enumerate(ivars)
            k_i > 1 && push!(idx_str_parts, ",")
            push!(idx_str_parts, esc(iv))
        end
        nm_expr = Expr(:call, GlobalRef(Base, :string), String(nm), "[", idx_str_parts..., "]")
        call_expr = :($(_REF_VAR)($m_inner, $init_ast; name=$nm_expr, lb=$lb_ast, ub=$ub_ast, unit=$unit_ast))
        comp_expr = Expr(:comprehension, Expr(:generator, call_expr, iters...))
        wrapped = :($(_REF_MAYBE_AXIS_ARRAY)($comp_expr, $(Expr(:tuple, rtmps...))))
        return (nm, Expr(:let, Expr(:block, rbindings...), wrapped))
    end
end

"""
    @variables m begin ... end
    @variables m 0.0 <= x[1:n] <= 10.0, start = 1.0, unit = "kW"
    @variables(m, T_out; start = 300.0, unit = "K")

声明模型变量（100% 卫生宏：支持函数内调用、Unicode 变量名、1D/2D 向量矩阵、命名轴 `Q[devices]`、带名索引推导 `x[i=1:3]`、上下界与单位）。
"""
macro variables(args...)
    m_sym, block, extra_kws = _unpack_macro_args("@variables", args)
    items = (block isa Expr && block.head == :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]
    isempty(items) && return :nothing
    use_tmp = !(m_sym isa Symbol)
    m_tmp = use_tmp ? gensym("lura_model") : nothing
    m_ref = use_tmp ? m_tmp : esc(m_sym)
    parsed = Tuple{Symbol,Any}[_parse_var_item(m_ref, it, extra_kws) for it in items]
    if !use_tmp
        stmts = [:($(esc(nm)) = $rhs) for (nm, rhs) in parsed]
        return Expr(:block, stmts..., :nothing)
    end
    if length(parsed) == 1
        nm, rhs = parsed[1]
        return Expr(:block, :($(esc(nm)) = $(Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), rhs))), :nothing)
    end
    lhs_tuple = Expr(:tuple, [esc(nm) for (nm, _) in parsed]...)
    inner_stmts = [:($(esc(nm)) = $rhs) for (nm, rhs) in parsed]
    ret_tuple = Expr(:tuple, [esc(nm) for (nm, _) in parsed]...)
    let_expr = Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), Expr(:block, inner_stmts..., ret_tuple))
    return Expr(:block, Expr(:(=), lhs_tuple, let_expr), :nothing)
end

"""
    @variable(m, expr, kws...)

单变量/数组变量声明宏（与 `@variables` 共享完全相同的宏卫生、向量/命名轴/稀疏条件变量、单次求值、分号关键字与边界语法，并返回注册对象）。
"""
macro variable(args...)
    m_sym, expr, extra_kws = _unpack_macro_args("@variable", args)
    if m_sym isa Symbol
        nm, rhs = _parse_var_item(esc(m_sym), expr, extra_kws)
        return :($(esc(nm)) = $rhs)
    end
    m_tmp = gensym("lura_model")
    nm, rhs = _parse_var_item(m_tmp, expr, extra_kws)
    return :($(esc(nm)) = $(Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), rhs)))
end

# ---------------------------------------------------------------------------
# 中间符号表达式宏：@expression / @expressions（不增加额外状态变量）
# ---------------------------------------------------------------------------

function _parse_expr_item(item)::Tuple{Union{Nothing,Symbol},Any}
    if item isa Expr && item.head == :(=)
        ti = _parse_target(item.args[1])
        rhs = item.args[2]
        if ti !== nothing
            kind, nm, ranges, ivars, conds = ti
            if kind == :scalar
                return (nm, :($(_REF_AS_NODE)($(esc(rhs)))))
            elseif kind == :sparse_comprehension
                return (nm, _build_sparse_dict_expr(GlobalRef(Core, :nothing), _REF_ABSTRACT_NODE, ivars, ranges, conds,
                    _ -> :($(_REF_AS_NODE)($(esc(rhs))))))
            elseif kind == :comprehension
                rtmps = [gensym("lura_ax$(k_i)") for k_i in 1:length(ranges)]
                rbindings = [Expr(:(=), rt, esc(r)) for (rt, r) in zip(rtmps, ranges)]
                iters = [Expr(:(=), esc(iv), rt) for (iv, rt) in zip(ivars, rtmps)]
                comp_expr = Expr(:comprehension, Expr(:generator, :($(_REF_AS_NODE)($(esc(rhs)))), iters...))
                wrapped = :($(_REF_MAYBE_AXIS_ARRAY)($comp_expr, $(Expr(:tuple, rtmps...))))
                return (nm, Expr(:let, Expr(:block, rbindings...), wrapped))
            else
                # `e[1:3] = expr_vec`（校验声明索引维度与右值数组尺寸完全一致）
                nm_str = String(nm)
                rtmps = [gensym("lura_ax$(k_i)") for k_i in 1:length(ranges)]
                rbindings = [Expr(:(=), rt, esc(r)) for (rt, r) in zip(rtmps, ranges)]
                arr_sym = gensym("lura_expr_arr")
                exp_shape_sym = gensym("lura_exp_shape")
                exp_shape = Expr(:tuple, [:($(GlobalRef(Base, :length))($rt)) for rt in rtmps]...)
                arr_expr = Expr(:call, GlobalRef(Base, :map), _REF_AS_NODE, esc(rhs))
                err_msg_expr = Expr(:call, GlobalRef(Base, :string),
                    "@expression 数组 `", nm_str, "` 声明尺寸为 ", exp_shape_sym,
                    "，但右值数组尺寸为 ", :($(GlobalRef(Base, :size))($(arr_sym))), "。")
                check_and_wrap = Expr(:block,
                    :($(arr_sym) = $arr_expr),
                    :($(exp_shape_sym) = $exp_shape),
                    :($(GlobalRef(Base, :size))($(arr_sym)) == $(exp_shape_sym) || throw($(GlobalRef(Base, :DimensionMismatch))($(err_msg_expr)))),
                    :($(_REF_MAYBE_AXIS_ARRAY)($(arr_sym), $(Expr(:tuple, rtmps...)))),
                )
                return (nm, Expr(:let, Expr(:block, rbindings...), check_and_wrap))
            end
        end
    end
    return (nothing, :($(_REF_AS_NODE)($(esc(item)))))
end

"""
    @expression(m, name = expr)
    @expression(m, name, expr)
    @expression(m, expr)

中间符号表达式声明宏（在方程与目标函数中复用中间物理量而不引入多余状态变量，100% 卫生，支持二参赋值、二参匿名与三参具名写法）。
"""
macro expression(m_sym, item)
    nm, rhs = _parse_expr_item(item)
    m_check = :($(esc(m_sym)) isa $(GlobalRef(@__MODULE__, :Model)) || throw(ArgumentError("@expression 第一个参数须为 Lura.Model。（修复建议：请传入已创建的 Model 对象。）")))
    if nm === nothing
        return Expr(:block, m_check, rhs)
    else
        return Expr(:block, m_check, :($(esc(nm)) = $rhs))
    end
end

macro expression(m_sym, name_target, expr)
    nm, rhs = _parse_expr_item(Expr(:(=), name_target, expr))
    m_check = :($(esc(m_sym)) isa $(GlobalRef(@__MODULE__, :Model)) || throw(ArgumentError("@expression 第一个参数须为 Lura.Model。（修复建议：请传入已创建的 Model 对象。）")))
    nm === nothing && throw(ArgumentError("@expression 三参数形式的第二个参数须为变量名或索引目标，收到 `$(name_target)`。（修复建议：例如 `@expression(m, avg_power, sum(P) / 3)`。）"))
    return Expr(:block, m_check, :($(esc(nm)) = $rhs))
end

"""
    @expressions m begin
        ΔT = T_hot - T_cold
        Q_hx = U * A * ΔT
        q[i=1:3] = c[i] * P[i]
    end

批量声明可复用的中间符号表达式（不增加 ESML 求解变量数，支持标量与带名/命名轴推导式）。
"""
macro expressions(m_sym, block)
    items = (block isa Expr && block.head == :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]
    isempty(items) && return :nothing
    m_check = :($(esc(m_sym)) isa $(GlobalRef(@__MODULE__, :Model)) || throw(ArgumentError("@expressions 第一个参数须为 Lura.Model。（修复建议：请传入已创建的 Model 对象。）")))
    stmts = Any[m_check]
    for it in items
        nm, rhs = _parse_expr_item(it)
        if nm === nothing
            throw(ArgumentError("@expressions 块内每项需具名赋值，收到 `$(it)`。（修复建议：例如 `Q_hx = U * A * ΔT`。）"))
        end
        push!(stmts, :($(esc(nm)) = $rhs))
    end
    push!(stmts, :nothing)
    return Expr(:block, stmts...)
end

# ---------------------------------------------------------------------------
# 方程与约束宏：@equations / @constraint
# ---------------------------------------------------------------------------

function _cmp_op_call(op, lhs, rhs)
    if op in (:(==), :~)
        return Expr(:call, GlobalRef(Base, :~), lhs, rhs)
    elseif op in (:(<=), :≤)
        return Expr(:call, GlobalRef(Base, :(<=)), lhs, rhs)
    elseif op in (:(>=), :≥)
        return Expr(:call, GlobalRef(Base, :(>=)), lhs, rhs)
    elseif op == Symbol(".==") || op == Symbol(".~")
        return Expr(:call, GlobalRef(Base, :broadcast), GlobalRef(Base, :~), lhs, rhs)
    elseif op == Symbol(".<=") || op == Symbol(".≤")
        return Expr(:call, GlobalRef(Base, :broadcast), GlobalRef(Base, :(<=)), lhs, rhs)
    elseif op == Symbol(".>=") || op == Symbol(".≥")
        return Expr(:call, GlobalRef(Base, :broadcast), GlobalRef(Base, :(>=)), lhs, rhs)
    else
        throw(ArgumentError(
            "约束中不支持的比较运算符 `$(op)`。（修复建议：请使用 `~`、`==`、`<=`（`≤`）、`>=`（`≥`）或对应广播版本 `.<=`/`.>=`。）"
        ))
    end
end

function _emit_eq_call(m_ref, eq_expr, eq_name::Union{Nothing,String})
    if eq_name === nothing
        return :($(_REF_EQ)($m_ref, $eq_expr))
    else
        return :($(_REF_EQ)($m_ref, $eq_expr; name=$eq_name))
    end
end

function _rewrite_eq_body(body)
    if body isa Expr && body.head == :call && length(body.args) == 3
        op = body.args[1]
        if op == :(==)
            return Expr(:call, GlobalRef(Base, :~), esc(body.args[2]), esc(body.args[3]))
        elseif op == Symbol(".==")
            return Expr(:call, GlobalRef(Base, :broadcast), GlobalRef(Base, :~), esc(body.args[2]), esc(body.args[3]))
        elseif op == :≤
            return Expr(:call, GlobalRef(Base, :(<=)), esc(body.args[2]), esc(body.args[3]))
        elseif op == :≥
            return Expr(:call, GlobalRef(Base, :(>=)), esc(body.args[2]), esc(body.args[3]))
        elseif op == Symbol(".<=") || op == Symbol(".≤")
            return Expr(:call, GlobalRef(Base, :broadcast), GlobalRef(Base, :(<=)), esc(body.args[2]), esc(body.args[3]))
        elseif op == Symbol(".>=") || op == Symbol(".≥")
            return Expr(:call, GlobalRef(Base, :broadcast), GlobalRef(Base, :(>=)), esc(body.args[2]), esc(body.args[3]))
        end
    end
    return esc(body)
end

function _expand_generator_to_loops(m_ref, gen_expr, eq_name::Union{Nothing,String})
    # 递归拆解 :flatten / :generator / :filter 为嵌套 for/if 循环，统一经 _expand_eq_stmt 支持链式比较、双层扁平推导与条件过滤
    if gen_expr isa Expr && gen_expr.head == :flatten && length(gen_expr.args) == 1
        return _expand_generator_to_loops(m_ref, gen_expr.args[1], eq_name)
    elseif gen_expr isa Expr && gen_expr.head == :generator && length(gen_expr.args) >= 2
        body = gen_expr.args[1]
        iters = gen_expr.args[2:end]
        inner = if body isa Expr && (body.head == :generator || body.head == :flatten)
            _expand_generator_to_loops(m_ref, body, eq_name)
        else
            _expand_eq_stmt(m_ref, body; eq_name=eq_name)
        end
        res = inner
        for k in length(iters):-1:1
            it = iters[k]
            if it isa Expr && it.head == :filter && length(it.args) >= 2
                cond = it.args[1]
                f_iters = it.args[2:end]
                res = Expr(:if, esc(cond), res)
                for fk in length(f_iters):-1:1
                    res = Expr(:for, esc(f_iters[fk]), res)
                end
            else
                res = Expr(:for, esc(it), res)
            end
        end
        return res
    else
        return _expand_eq_stmt(m_ref, gen_expr; eq_name=eq_name)
    end
end

function _expand_eq_stmt(m_ref, stmt; eq_name::Union{Nothing,String}=nothing)
    if stmt isa Expr && stmt.head == :block
        sub_stmts = filter(x -> !(x isa LineNumberNode), stmt.args)
        isempty(sub_stmts) && return GlobalRef(Core, :nothing)
        return Expr(:block, [_expand_eq_stmt(m_ref, s; eq_name=eq_name) for s in sub_stmts]...)
    elseif stmt isa Expr && stmt.head == :for
        loop_spec = stmt.args[1]
        body = stmt.args[2]
        body_stmts = (body isa Expr && body.head == :block) ? filter(x -> !(x isa LineNumberNode), body.args) : Any[body]
        m_inner = gensym("lura_model_inner")
        expanded = [_expand_eq_stmt(m_inner, s; eq_name=eq_name) for s in body_stmts]
        return Expr(:let, Expr(:(=), m_inner, m_ref), Expr(:for, esc(loop_spec), Expr(:block, expanded...)))
    elseif stmt isa Expr && stmt.head in (:if, :elseif)
        cond = stmt.args[1]
        then_body = stmt.args[2]
        then_stmts = (then_body isa Expr && then_body.head == :block) ? filter(x -> !(x isa LineNumberNode), then_body.args) : Any[then_body]
        then_blk = Expr(:block, [_expand_eq_stmt(m_ref, s; eq_name=eq_name) for s in then_stmts]...)
        if length(stmt.args) == 3
            else_body = stmt.args[3]
            if else_body isa Expr && else_body.head == :elseif
                return Expr(stmt.head, esc(cond), then_blk, _expand_eq_stmt(m_ref, else_body; eq_name=eq_name))
            else
                else_stmts = (else_body isa Expr && else_body.head == :block) ? filter(x -> !(x isa LineNumberNode), else_body.args) : Any[else_body]
                else_blk = Expr(:block, [_expand_eq_stmt(m_ref, s; eq_name=eq_name) for s in else_stmts]...)
                return Expr(stmt.head, esc(cond), then_blk, else_blk)
            end
        else
            return Expr(stmt.head, esc(cond), then_blk)
        end
    elseif stmt isa Expr && stmt.head == :comprehension && length(stmt.args) == 1 && stmt.args[1] isa Expr && (stmt.args[1].head == :generator || stmt.args[1].head == :flatten)
        # 推导式方程：原生支持单层、双层扁平 :flatten、带 if 过滤以及体部链式双边不等式（如 `[0 <= P[i] <= 10 for i in 1:n]`）
        gen = stmt.args[1]
        m_inner = gensym("lura_model_inner")
        return Expr(:let, Expr(:(=), m_inner, m_ref), _expand_generator_to_loops(m_inner, gen, eq_name))
    elseif stmt isa Expr && stmt.head == :flatten
        m_inner = gensym("lura_model_inner")
        return Expr(:let, Expr(:(=), m_inner, m_ref), _expand_generator_to_loops(m_inner, stmt, eq_name))
    elseif stmt isa Expr && stmt.head == :comparison && length(stmt.args) >= 5 && isodd(length(stmt.args))
        # 任意长度链式比较约束：`0.0 <= x + y <= 10.0` 或 `0.0 <= x <= y <= 10.0`（中间项单次求值）
        n_pairs = (length(stmt.args) - 1) ÷ 2
        if n_pairs == 2
            a, op1, mid, op2, b = stmt.args[1], stmt.args[2], stmt.args[3], stmt.args[4], stmt.args[5]
            mid_tmp = gensym("lura_mid")
            c1 = _cmp_op_call(op1, esc(a), mid_tmp)
            c2 = _cmp_op_call(op2, mid_tmp, esc(b))
            n1 = eq_name === nothing ? nothing : "$(eq_name)_lo"
            n2 = eq_name === nothing ? nothing : "$(eq_name)_hi"
            return Expr(:let, Expr(:(=), mid_tmp, esc(mid)),
                Expr(:block, _emit_eq_call(m_ref, c1, n1), _emit_eq_call(m_ref, c2, n2)))
        else
            terms = Any[stmt.args[2*k - 1] for k in 1:(n_pairs + 1)]
            ops = Any[stmt.args[2*k] for k in 1:n_pairs]
            tmps = [gensym("lura_c$(k)") for k in 1:length(terms)]
            bindings = [Expr(:(=), tmps[k], esc(terms[k])) for k in 1:length(terms)]
            calls = Any[]
            for k in 1:n_pairs
                ck = _cmp_op_call(ops[k], tmps[k], tmps[k + 1])
                nk = eq_name === nothing ? nothing : "$(eq_name)_$(k)"
                push!(calls, _emit_eq_call(m_ref, ck, nk))
            end
            return Expr(:let, Expr(:block, bindings...), Expr(:block, calls...))
        end
    else
        return _emit_eq_call(m_ref, _rewrite_eq_body(stmt), eq_name)
    end
end

"""
    @equations m begin ... end

注册模型方程与不等式约束（100% 卫生宏，模型表达式严格单次求值；支持 `~` / `==` / `<=` / `>=`、链式双边不等式、广播 `x .~ y` / `x .== y`、推导式方程及块内 `for` / `if` / `elseif` 控制流）。
"""
macro equations(m_sym, block)
    items = (block isa Expr && block.head == :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]
    isempty(items) && return :nothing
    if m_sym isa Symbol
        stmts = [_expand_eq_stmt(esc(m_sym), it) for it in items]
        return Expr(:block, stmts..., :nothing)
    end
    m_tmp = gensym("lura_model")
    stmts = [_expand_eq_stmt(m_tmp, it) for it in items]
    return Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), Expr(:block, stmts..., :nothing))
end

"""
    @constraint(m, expr)
    @constraint(m, name, expr)

约束声明宏（支持匿名与具名约束、非符号模型表达式单次求值、`==`/`.==` 自动重写、链式双边不等式 `lb <= expr <= ub` / `lb .<= P .<= ub` 与向量广播）。
"""
macro constraint(m_sym, expr)
    if m_sym isa Symbol
        return _expand_eq_stmt(esc(m_sym), expr)
    end
    m_tmp = gensym("lura_model")
    return Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), _expand_eq_stmt(m_tmp, expr))
end

macro constraint(m_sym, name_arg, expr)
    eq_name = name_arg isa Symbol ? String(name_arg) :
              name_arg isa AbstractString ? String(name_arg) :
              throw(ArgumentError("@constraint 约束名称 `$(name_arg)` 须为标识符或字符串。（修复建议：示例 `@constraint(m, balance, x + y == 10)`。）"))
    if m_sym isa Symbol
        return _expand_eq_stmt(esc(m_sym), expr; eq_name=eq_name)
    end
    m_tmp = gensym("lura_model")
    return Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), _expand_eq_stmt(m_tmp, expr; eq_name=eq_name))
end

function _expand_constraint_block_item(m_ref, it)
    if it isa Expr && it.head == :tuple && length(it.args) == 2 && (it.args[1] isa Symbol || it.args[1] isa AbstractString)
        return _expand_eq_stmt(m_ref, it.args[2]; eq_name=String(it.args[1]))
    end
    return _expand_eq_stmt(m_ref, it)
end

"""
    @constraints m begin
        power_balance, sum(P) == P_load
        ramp_band, 0.0 <= P[1] + P[2] <= 15.0
        P[3] >= 0.5
    end

批量约束声明宏（100% 卫生宏，非符号模型表达式严格单次求值）：
支持块内具名约束（`约束名, 表达式`，结果直接进入 `residuals(m)[:约束名]`）、链式多边不等式、广播与 `for`/`if` 控制流。
"""
macro constraints(m_sym, block)
    items = (block isa Expr && block.head == :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]
    isempty(items) && return :nothing
    if m_sym isa Symbol
        stmts = [_expand_constraint_block_item(esc(m_sym), it) for it in items]
        return Expr(:block, stmts..., :nothing)
    end
    m_tmp = gensym("lura_model")
    stmts = [_expand_constraint_block_item(m_tmp, it) for it in items]
    return Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), Expr(:block, stmts..., :nothing))
end

"""
    @objective m Min expr
    @objective m Max expr

声明优化模型的目标函数（100% 卫生宏，支持 `Min`/`Max`/`:min`/`:max` 与 `sum(xs)` / `dot(c, P)` 等聚合表达式）。
"""
macro objective(m_sym, sense, expr)
    raw_sense = sense isa QuoteNode ? sense.value : sense
    raw_sense isa Symbol || throw(ArgumentError("无效的优化方向 $(sense)。（修复建议：仅支持 Min / Max 或 :min / :max。）"))
    s_low = lowercase(String(raw_sense))
    s_sym = if s_low in ("min", "minimize")
        :min
    elseif s_low in ("max", "maximize")
        :max
    else
        throw(ArgumentError("无效的优化方向 $(sense)。（修复建议：仅支持 Min / Max 或 :min / :max。）"))
    end
    return :($(_REF_OBJ)($(esc(m_sym)), $(esc(expr)); sense=$(QuoteNode(s_sym))))
end

# ---------------------------------------------------------------------------
# 显式多任务卫生宏：@add_task / @tasks（绝不遮蔽 Base.Task 与 Base.@task）
# ---------------------------------------------------------------------------

function _normalize_task_kind(raw)
    sym = if raw isa QuoteNode && raw.value isa Symbol
        raw.value
    elseif raw isa Symbol
        raw
    else
        throw(ArgumentError(
            "@add_task/@tasks 任务类型 `$(raw)` 格式无效。" *
            "（修复建议：请使用 `steady`（稳态）、`simulate`（动态仿真）或 `optimize`（优化）。）"
        ))
    end
    k = Symbol(lowercase(String(sym)))
    k in (:steady, :simulate, :optimize) || throw(ArgumentError(
        "@add_task/@tasks 不支持的任务类型 `$(sym)`。" *
        "（修复建议：可选任务类型为 `steady`、`simulate` 或 `optimize`，例如 `@add_task m cool_30s simulate tspan=(0.0, 30.0) dt=0.1`。）"
    ))
    return QuoteNode(k)
end

function _build_task_call(m_ref, name_str::String, kind_qn::QuoteNode, kws::Vector{Pair{Symbol,Any}})
    tspan_expr = _MACRO_DEFAULT
    dt_expr = _MACRO_DEFAULT
    obs_expr = _MACRO_DEFAULT
    for (k, v) in kws
        if k == :tspan
            tspan_expr = v
        elseif k == :dt
            dt_expr = v
        elseif k == :observables
            obs_expr = v
        else
            throw(ArgumentError(
                "@add_task/@tasks 不支持的关键字参数 `$(k)`。" *
                "（修复建议：仅支持 `tspan`（如 `tspan=(0.0, 30.0)`）、`dt`（如 `dt=0.1`）和 `observables`（如 `observables=[\"T\"]`）。）"
            ))
        end
    end
    tspan_ast = _esc_or_default(tspan_expr, (0.0, 10.0))
    dt_ast = _esc_or_default(dt_expr, 0.1)
    obs_ast = _esc_or_default(obs_expr, Expr(:ref, GlobalRef(Core, :String)))
    task_expr = :($(_REF_LURA_TASK)($name_str, $kind_qn; tspan=$tspan_ast, dt=$dt_ast, observables=$obs_ast))
    return :($(_REF_ADD_TASK)($m_ref, $task_expr))
end

"""
    @add_task m name kind [tspan=(0.0, 10.0)] [dt=0.1] [observables=String[]]

向模型注册单个显式求解任务并返回 `LuraTask`（100% 卫生宏，不遮蔽 `Base.Task` 与 `Base.@task`）。
"""
macro add_task(args...)
    semicolon_kws = Any[]
    rest = args
    if !isempty(args) && args[1] isa Expr && args[1].head == :parameters
        append!(semicolon_kws, args[1].args)
        rest = args[2:end]
    end
    length(rest) >= 3 || throw(ArgumentError(
        "@add_task 参数不足。" *
        "（修复建议：请写成 `@add_task m 任务名 类型 [tspan=...] [dt=...]`，例如 `@add_task m cool_30s simulate tspan=(0.0, 30.0) dt=0.1`。）"
    ))
    m_sym, name_arg, kind_arg = rest[1], rest[2], rest[3]
    nm = name_arg isa Symbol ? String(name_arg) : name_arg isa AbstractString ? String(name_arg) : throw(ArgumentError(
        "@add_task 任务名称 `$(name_arg)` 须为标识符或字符串。（修复建议：例如 `@add_task m cool_30s simulate`。）"
    ))
    kind_qn = _normalize_task_kind(kind_arg)
    kws = Pair{Symbol,Any}[]
    for kw in vcat(Any[rest[4:end]...], semicolon_kws)
        _push_macro_kw!(kws, kw)
    end
    return _build_task_call(esc(m_sym), nm, kind_qn, kws)
end

function _parse_tasks_block_item(m_ref, item, default_kws::Vector{Pair{Symbol,Any}})
    core, item_kws = _split_item_and_kws(item, Any[])
    kws = vcat(default_kws, item_kws)
    if core isa Expr && core.head == :call && length(core.args) == 3 && core.args[1] == :(:)
        name_arg, kind_arg = core.args[2], core.args[3]
        nm = name_arg isa Symbol ? String(name_arg) : name_arg isa AbstractString ? String(name_arg) : throw(ArgumentError(
            "@tasks 任务名称 `$(name_arg)` 须为标识符或字符串。（修复建议：例如 `cool_30s : simulate, tspan=(0.0, 30.0), dt=0.1`。）"
        ))
        kind_qn = _normalize_task_kind(kind_arg)
        return _build_task_call(m_ref, nm, kind_qn, kws)
    end
    throw(ArgumentError(
        "@tasks 块内语法无法解析：`$(item)`。" *
        "（修复建议：请按 `任务名 : 类型, 可选参数...` 格式书写，例如 `cool_30s : simulate, tspan = (0.0, 30.0), dt = 0.1`。）"
    ))
end

"""
    @tasks m begin
        steady_design : steady
        cool_30s : simulate, tspan = (0.0, 30.0), dt = 0.1
    end

批量向模型注册多个显式求解任务（100% 卫生宏，非符号模型表达式仅求值一次，不遮蔽 `Base.Task` 与 `Base.@task`）。
"""
macro tasks(args...)
    m_sym, block, extra_kws = _unpack_macro_args("@tasks", args)
    items = (block isa Expr && block.head == :block) ? filter(x -> !(x isa LineNumberNode), block.args) : Any[block]
    isempty(items) && return :nothing
    default_kws = Pair{Symbol,Any}[]
    for kw in extra_kws
        _push_macro_kw!(default_kws, kw)
    end
    if m_sym isa Symbol || length(items) == 1
        stmts = [_parse_tasks_block_item(esc(m_sym), it, default_kws) for it in items]
        return Expr(:block, stmts..., :nothing)
    end
    m_tmp = gensym("lura_model")
    stmts = [_parse_tasks_block_item(m_tmp, it, default_kws) for it in items]
    return Expr(:let, Expr(:(=), m_tmp, esc(m_sym)), Expr(:block, stmts..., :nothing))
end
