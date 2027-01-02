# 双向 ESML-T / ESML XML 加载与直接运行（load_esml / load_xml / run_esml）

const _ESML_V3_XMLNS = "https://www.ai4energy.cn/esml/v3"

function _read_source_or_file(src_or_path::AbstractString)::String
    s = String(src_or_path)
    if !occursin('\n', s) && !occursin('\r', s) && isfile(s)
        return read(s, String)
    end
    return s
end

"""
    run_esml(src_or_path::AbstractString; backend=LocalBackend(), task=nothing, disp=false) -> SolveResult

直接运行 ESML-T v3.0 文本、标准 ESML v3.0 XML 或对应的磁盘文件路径，支持通过 `AbstractBackend` 切换本地或远端求解。
"""
function run_esml(
    src_or_path::AbstractString;
    backend::AbstractBackend=LocalBackend(),
    task::Union{Nothing,AbstractString,Symbol}=nothing,
    disp::Bool=false,
)::SolveResult
    src = _read_source_or_file(src_or_path)
    task_str = task === nothing ? nothing : String(task)
    t_start = time_ns()
    raw = run_source(backend, src; task=task_str)
    elapsed_ms = (time_ns() - t_start) / 1e6

    details = get(raw, "details", Dict{String,Any}())
    kind_str = details isa Dict{String,Any} ? lowercase(string(something(get(details, "kind", "steady"), "steady"))) : "steady"
    mode = kind_str == "simulate" ? :simulate : (kind_str == "optimize" ? :optimize : :steady)
    task_name = details isa Dict{String,Any} ? string(something(get(details, "task", something(task, "default")), "default")) : string(something(task, "default"))

    obs = get(raw, "observables", Dict{String,Any}())
    vals = Dict{String,Float64}()
    units_map = Dict{String,String}()
    if obs isa Dict{String,Any}
        for (k, v) in obs
            ks = String(k)
            if v isa Real
                vals[ks] = Float64(v)
            elseif v isa AbstractVector && !isempty(v)
                vals[ks] = Float64(v[end])
            end
            um = match(r"\[([^\]]+)\]$", ks)
            um !== nothing && (units_map[ks] = String(strip(um.captures[1])))
        end
    end
    times, trajs = _extract_times_and_series(raw)
    obj_raw = get(raw, "objective", nothing)
    obj_val = obj_raw isa Real ? Float64(obj_raw) : nothing
    blabel = backend_label(backend)
    res = SolveResult(true, mode, blabel, task_name, elapsed_ms, vals, units_map, times, trajs, obj_val, raw)

    if disp
        Printf.@printf("[Lura.jl] run_esml %s (%s | task=%s) ok=true in %.2f ms\n", String(mode), blabel, task_name, elapsed_ms)
        for k in sort!(collect(keys(vals)))
            Printf.@printf("  %-18s = %.8g\n", k, vals[k])
        end
        obj_val !== nothing && Printf.@printf("  %-18s = %.8g\n", "objective", obj_val)
    end
    return res
end

function _strip_esml_comment(line::AbstractString)::String
    idx = findfirst("//", line)
    return idx === nothing ? String(strip(line)) : String(strip(line[1:first(idx)-1]))
end

function _parse_esml_t_to_model(src::String; backend::AbstractBackend=LocalBackend())::Model
    doc_match = match(r"(?m)^\s*esml\s+([A-Za-z_][A-Za-z0-9_]*)\s+version\s+\"([^\"]+)\"", src)
    doc_name = doc_match === nothing ? "LoadedModel" : String(doc_match.captures[1])
    m = Model(doc_name; backend=backend)

    # 跟踪内部辅助边界参数、耦合零点参数、Unicode 原名映射与目标变量，避免回环膨胀与丢名
    bound_params = Dict{String,Float64}()
    cz_params = Set{String}()
    orig_name_map = Dict{String,String}()
    obj_expr_map = Dict{String,String}()
    raw_lines = split(src, '\n')

    for raw_line in raw_lines
        mm = match(r"^\s*//\s*@lura-name\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?)\s*$", raw_line)
        if mm !== nothing
            orig_name_map[String(mm.captures[1])] = String(strip(mm.captures[2]))
        end
    end

    in_model = false
    in_task = false
    cur_task_name = ""
    cur_task_kind = :steady
    cur_task_tspan = (0.0, 10.0)
    cur_task_obs = String[]

    for raw_line in raw_lines
        line = _strip_esml_comment(raw_line)
        isempty(line) && continue

        if !in_model && !in_task
            if startswith(line, "model ") && endswith(line, "{")
                in_model = true
                continue
            end
            tm = match(r"^task\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(steady|simulate|optimize)(?:\s*\([^)]*\))?\s*\{", line)
            if tm !== nothing
                in_task = true
                cur_task_name = String(tm.captures[1])
                cur_task_kind = Symbol(tm.captures[2])
                cur_task_tspan = (0.0, 10.0)
                cur_task_obs = String[]
                if endswith(line, "}")
                    add_task!(m, LuraTask(cur_task_name, cur_task_kind; tspan=cur_task_tspan, observables=cur_task_obs))
                    in_task = false
                end
                continue
            end
        elseif in_model
            if line == "}"
                in_model = false
                continue
            end
            # param name [: Type] [unit] = val
            pm = match(r"^param\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*([A-Za-z_][A-Za-z0-9_]*))?(?:\s*\[([^\]]+)\])?\s*=\s*([^\s;]+)", line)
            if pm !== nothing
                pname = String(pm.captures[1])
                pty = pm.captures[2] === nothing ? "Real" : String(pm.captures[2])
                pu = pm.captures[3] === nothing ? nothing : String(strip(pm.captures[3]))
                pval = parse(Float64, pm.captures[4])
                if startswith(pname, "_lbv_") || startswith(pname, "_ubv_")
                    bound_params[pname] = pval
                elseif startswith(pname, "_lbz_") || startswith(pname, "_ubz_")
                    # 仿射单位状态变量边界零点辅助参数，不作为用户参数重复注册
                    continue
                elseif startswith(pname, "_cz_")
                    # 带单位耦合不等式零点辅助参数，记录后用于还原原不等式
                    push!(cz_params, pname)
                    continue
                else
                    disp_name = get(orig_name_map, pname, pname)
                    p_obj = Param(m, pval; name=disp_name, unit=pu, esml_type=(pty == "Real" ? nothing : pty))
                    if p_obj.esml_name != pname
                        p_obj.esml_name = pname
                        push!(m._used_esml_names, pname)
                    end
                end
                continue
            end
            # [decision] [state|discrete] var name [: Type] [unit] [(attrs)] [in [lb, ub]] [init val]
            vm = match(
                r"^(?:(?:decision|state|discrete)\s+)*var\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*([A-Za-z_][A-Za-z0-9_]*))?(?:\s*\[([^\]]+)\])?(.*)$",
                line,
            )
            if vm !== nothing
                vname = String(vm.captures[1])
                vty = vm.captures[2] === nothing ? "Real" : String(vm.captures[2])
                vu = vm.captures[3] === nothing ? nothing : String(strip(vm.captures[3]))
                rest = replace(String(vm.captures[4]), r"\([^)]*\)" => "")
                vlb = nothing
                vub = nothing
                bm = match(r"\bin\s*\[\s*([^,\]]+?)\s*,\s*([^\]]+?)\s*\]", rest)
                if bm !== nothing
                    lb_s = strip(String(bm.captures[1]))
                    ub_s = strip(String(bm.captures[2]))
                    if lb_s != ".."
                        pv = tryparse(Float64, lb_s)
                        pv !== nothing && isfinite(pv) && (vlb = pv)
                    end
                    if ub_s != ".."
                        pv = tryparse(Float64, ub_s)
                        pv !== nothing && isfinite(pv) && (vub = pv)
                    end
                end
                im = match(r"\binit\s+([^\s;]+)", rest)
                vinit = im === nothing ? 0.0 : parse(Float64, String(im.captures[1]))
                vname == "obj_expr_1" && continue
                disp_name = get(orig_name_map, vname, vname)
                v_obj = Var(m, vinit; name=disp_name, lb=vlb, ub=vub, unit=vu, esml_type=(vty == "Real" ? nothing : vty))
                if v_obj.esml_name != vname
                    v_obj.esml_name = vname
                    push!(m._used_esml_names, vname)
                end
                continue
            end
            # eq / con
            em = match(r"^(eq|con)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+?)\s*(<=|>=|=)\s*(.+)$", line)
            if em !== nothing
                kw, ename, lhs, op, rhs = String.(em.captures)
                lhs = strip(lhs)
                rhs = strip(rhs)
                if ename == "eq_obj_expr_1" && lhs == "obj_expr_1"
                    obj_expr_map["obj_expr_1"] = String(rhs)
                    continue
                end
                # 还原带单位耦合不等式 `(A - B) op _cz_*` -> `A op B`
                if kw == "con" && (rhs in cz_params)
                    # 剥离最外层配对括号并按顶层 `-` 拆分
                    inner_lhs = lhs
                    if startswith(inner_lhs, "(") && endswith(inner_lhs, ")")
                        inner_lhs = strip(inner_lhs[2:end-1])
                    end
                    split_pos = 0
                    depth = 0
                    for (ci, ch) in enumerate(inner_lhs)
                        if ch == '('
                            depth += 1
                        elseif ch == ')'
                            depth -= 1
                        elseif ch == '-' && depth == 0 && ci > 1
                            split_pos = ci
                            break
                        end
                    end
                    if split_pos > 0
                        new_lhs = strip(inner_lhs[1:prevind(inner_lhs, split_pos)])
                        new_rhs = strip(inner_lhs[nextind(inner_lhs, split_pos):end])
                        if !isempty(new_lhs) && !isempty(new_rhs)
                            Equation!(m, LuraEq(LuraRawExpr(String(new_lhs)), op, LuraRawExpr(String(new_rhs)); name=ename))
                            continue
                        end
                    end
                end
                # 还原变量上下界约束（兼容直接边界、无量纲状态边界、缩放带单位状态边界与仿射单位差值边界）
                if kw == "con" && (startswith(ename, "_lb_") || startswith(ename, "_ub_"))
                    is_lb = startswith(ename, "_lb_")
                    expected_op = is_lb ? ">=" : "<="
                    if op == expected_op
                        matched_v = nothing
                        matched_bval = nothing
                        # 1) 直接形式：`x >= val` 或 `x >= _lbv_x`
                        vi = findfirst(v -> v.esml_name == lhs, m.vars)
                        if vi !== nothing
                            bval = haskey(bound_params, rhs) ? bound_params[rhs] : tryparse(Float64, rhs)
                            if bval !== nothing
                                matched_v = vi
                                matched_bval = bval
                            end
                        end
                        # 2) 缩放带单位状态边界：`(1.0 * x) >= _lbv_x` 或 `1.0 * x >= _lbv_x`
                        if matched_v === nothing
                            ms = match(r"^\(?\s*1(?:\.0+)?\s*\*\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)?$", lhs)
                            if ms !== nothing
                                vi2 = findfirst(v -> v.esml_name == String(ms.captures[1]), m.vars)
                                bval = haskey(bound_params, rhs) ? bound_params[rhs] : tryparse(Float64, rhs)
                                if vi2 !== nothing && bval !== nothing
                                    matched_v = vi2
                                    matched_bval = bval
                                end
                            end
                        end
                        # 3) 差值状态边界：`(x - val) >= 0.0`、`(x - (-5.0)) >= 0.0` 或 `(x - _lbv_x) >= _lbz_x`
                        if matched_v === nothing
                            md = match(r"^\(?\s*([A-Za-z_][A-Za-z0-9_]*)\s*-\s*\(?\s*([^\s\(\)]+)\s*\)?\s*\)?$", lhs)
                            if md !== nothing
                                vi3 = findfirst(v -> v.esml_name == String(md.captures[1]), m.vars)
                                tok = String(md.captures[2])
                                bval = haskey(bound_params, tok) ? bound_params[tok] : tryparse(Float64, tok)
                                rhs_is_zero = (tryparse(Float64, rhs) == 0.0) || startswith(rhs, "_lbz_") || startswith(rhs, "_ubz_")
                                if vi3 !== nothing && bval !== nothing && rhs_is_zero
                                    matched_v = vi3
                                    matched_bval = bval
                                end
                            end
                        end
                        if matched_v !== nothing && matched_bval !== nothing
                            if is_lb
                                m.vars[matched_v].lb = matched_bval
                            else
                                m.vars[matched_v].ub = matched_bval
                            end
                            continue
                        end
                    end
                end
                Equation!(m, LuraEq(LuraRawExpr(String(lhs)), op, LuraRawExpr(String(rhs)); name=ename))
                continue
            end
            # obj min|max name : expr
            om = match(r"^obj\s+(min|max)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)$", line)
            if om !== nothing
                sense = om.captures[1] == "max" ? :max : :min
                oexpr = strip(String(om.captures[3]))
                resolved = get(obj_expr_map, oexpr, oexpr)
                Objective!(m, LuraRawExpr(resolved); sense=sense)
                continue
            end
        elseif in_task
            if line == "}"
                add_task!(m, LuraTask(cur_task_name, cur_task_kind; tspan=cur_task_tspan, observables=cur_task_obs))
                in_task = false
                continue
            end
            tsm = match(r"^tspan\s+([+-]?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)\s*([A-Za-z]+)\s*\.\.\s*([+-]?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)\s*([A-Za-z]+)", line)
            if tsm !== nothing
                t0_si = unit_to_si(parse(Float64, tsm.captures[1]), String(tsm.captures[2]))
                t1_si = unit_to_si(parse(Float64, tsm.captures[3]), String(tsm.captures[4]))
                cur_task_tspan = (t0_si, t1_si)
                continue
            end
            obm = match(r"^obs\s+([A-Za-z_][A-Za-z0-9_\.]*)", line)
            if obm !== nothing
                path = String(obm.captures[1])
                vnm = occursin('.', path) ? String(last(split(path, '.'))) : path
                push!(cur_task_obs, vnm)
                continue
            end
        end
    end

    m.raw_source = src
    return m
end

"""
    load_esml(src_or_path::AbstractString; backend=LocalBackend()) -> Model

从 ESML-T v3.0 文本或文件双向反序列化构建可继续编辑、检查与求解的 `Lura.Model`。
"""
function load_esml(src_or_path::AbstractString; backend::AbstractBackend=LocalBackend())::Model
    src = _read_source_or_file(src_or_path)
    stripped = lstrip(src)
    startswith(stripped, "<") && return load_xml(src; backend=backend)
    chk = ffi_check(src)
    if get(chk, "ok", false) !== true
        code = something(get(chk, "code", "PARSE"), "PARSE")
        msg = something(get(chk, "message", "ESML 语法校验失败"), "ESML 语法校验失败")
        error("load_esml 校验失败 [$(code)]: $(msg)")
    end
    return _parse_esml_t_to_model(src; backend=backend)
end

"""
    load_xml(xml_or_path::AbstractString; backend=LocalBackend()) -> Model

从标准 ESML v3 XML（`xmlns="https://www.ai4energy.cn/esml/v3"`，同时兼容新 Canonical XSD 容器格式与历史扁平 XML）文本或文件加载为 `Lura.Model`。
"""
function load_xml(xml_or_path::AbstractString; backend::AbstractBackend=LocalBackend())::Model
    xml = _read_source_or_file(xml_or_path)
    occursin(_ESML_V3_XMLNS, xml) ||
        error("load_xml 校验失败：XML 必须声明标准 ESML v3.0 命名空间 xmlns=\"$(_ESML_V3_XMLNS)\"。（修复建议：请检查根标签 <esml xmlns=\"$(_ESML_V3_XMLNS)\" ...>。）")

    esml_t = ffi_fmt(xml; to_xml=false)
    m = _parse_esml_t_to_model(esml_t; backend=backend)

    # 补充解析纯 XML（无 <?esml-t-canonical?> 处理指令时）中每个 <task> 对应的 <observable path="..."/>
    if !isempty(m.tasks) && all(t -> isempty(t.observables), m.tasks)
        task_obs_map = Dict{String,Vector{String}}()
        for tm in eachmatch(r"<task\b([^>]*)>([\s\S]*?)</task>", xml)
            attrs = String(tm.captures[1])
            body = String(tm.captures[2])
            nm_m = match(r"name=\"([^\"]+)\"", attrs)
            nm_m === nothing && continue
            tname = String(nm_m.captures[1])
            obs_list = String[]
            for om in eachmatch(r"<observable\s+[^>]*path=\"([^\"]+)\"", body)
                p = String(om.captures[1])
                push!(obs_list, occursin('.', p) ? String(last(split(p, '.'))) : p)
            end
            task_obs_map[tname] = obs_list
        end
        for (idx, t) in enumerate(m.tasks)
            if haskey(task_obs_map, t.name) && !isempty(task_obs_map[t.name])
                m.tasks[idx] = LuraTask(t.name, t.kind; tspan=t.tspan, dt=t.dt, observables=task_obs_map[t.name])
            end
        end
    end

    return m
end
