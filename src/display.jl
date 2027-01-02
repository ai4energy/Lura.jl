# 终端 REPL、Jupyter/Pluto HTML 与 LaTeX 数学公式富展示（全中文清晰排版 + XSS 防护）

function _html_escape(s::AbstractString)::String
    return replace(String(s), "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;")
end

function _md_escape(s::AbstractString)::String
    return replace(String(s), "|" => "\\|", "\n" => " ")
end

_mode_label(mode::Symbol) = mode == :steady ? "稳态" : mode == :simulate ? "动态仿真" : mode == :optimize ? "优化" : String(mode)

const _SPARK_CHARS = ('▁', '▂', '▃', '▄', '▅', '▆', '▇', '█')

function _sparkline(vals::AbstractVector{<:Real}; width::Int=12)::String
    n = length(vals)
    n < 2 && return ""
    # 等间隔采样至 width 个点
    idxs = n <= width ? collect(1:n) : [clamp(round(Int, 1 + (i - 1) * (n - 1) / (width - 1)), 1, n) for i in 1:width]
    samples = Float64[Float64(vals[i]) for i in idxs]
    all(isfinite, samples) || return ""
    lo, hi = extrema(samples)
    span = hi - lo
    io = IOBuffer()
    for s in samples
        level = span <= 1e-15 ? 4 : clamp(round(Int, 1 + 7 * (s - lo) / span), 1, 8)
        write(io, _SPARK_CHARS[level])
    end
    return String(take!(io))
end

# ---------------------------------------------------------------------------
# 紧凑 show 与 MIME"text/plain" 详显
# ---------------------------------------------------------------------------

Base.show(io::IO, node::AbstractLuraNode) = print(io, display_expr(node))
Base.show(io::IO, eq::LuraEq) = print(io, display_expr(eq.lhs), " ", eq.op, " ", display_expr(eq.rhs))
Base.show(io::IO, ::LocalBackend) = print(io, "LocalBackend()")
Base.show(io::IO, b::RemoteBackend) = print(io, "RemoteBackend(\"$(b.url)\"; timeout=$(b.timeout))")

function Base.show(io::IO, ::MIME"text/plain", p::LuraParam)
    u = p.unit === nothing ? "" : " [$(p.unit)]"
    print(io, "LuraParam $(p.name) = $(p.val)$(u)")
end

function Base.show(io::IO, ::MIME"text/plain", v::LuraVar)
    rng = (v.lb !== nothing || v.ub !== nothing) ? " ∈ [$(v.lb === nothing ? "-∞" : v.lb), $(v.ub === nothing ? "+∞" : v.ub)]" : ""
    u = v.unit === nothing ? "" : " [$(v.unit)]"
    traj_s = isempty(v.trajectory) ? "" : ", 轨迹=$(length(v.trajectory))点"
    print(io, "LuraVar $(v.name)$(u)$(rng) (初值=$(v.init), 当前值=$(v.val)$(traj_s))")
end

function Base.show(io::IO, t::LuraTask)
    if t.kind == :simulate
        print(io, "LuraTask(\"$(t.name)\", :simulate; tspan=$(t.tspan), dt=$(t.dt))")
    else
        print(io, "LuraTask(\"$(t.name)\", :$(t.kind))")
    end
end

function Base.show(io::IO, ::MIME"text/plain", a::LuraAxisArray{T,1}) where {T}
    ks = a.axes_keys[1]
    println(io, "$(length(a))-element LuraAxisArray{$(T), 1} (键: $(join(repr.(ks), ", "))):")
    shown = min(length(a), 20)
    max_w = maximum(length(repr(ks[i])) for i in 1:shown; init=4)
    for i in 1:shown
        k_s = rpad(repr(ks[i]), max_w)
        v = a.data[i]
        if v isa LuraVar
            u = v.unit === nothing ? "" : " [$(v.unit)]"
            rng = (v.lb !== nothing || v.ub !== nothing) ? " ∈ [$(v.lb === nothing ? "-∞" : v.lb), $(v.ub === nothing ? "+∞" : v.ub)]" : ""
            println(io, "  $(k_s) => $(v.name)$(u)$(rng) (当前值=$(v.val))")
        elseif v isa LuraParam
            u = v.unit === nothing ? "" : " [$(v.unit)]"
            println(io, "  $(k_s) => $(v.name) = $(v.val)$(u)")
        else
            println(io, "  $(k_s) => $(v)")
        end
    end
    length(a) > shown && println(io, "  ... 其余 $(length(a) - shown) 项省略")
end

function Base.show(io::IO, ::MIME"text/html", a::LuraAxisArray{T,1}) where {T}
    ks = a.axes_keys[1]
    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:8px;padding:10px 14px;background:#fff;max-width:640px;">""")
    write(io, """<div style="font-weight:700;color:#15467d;font-size:13.5px;margin-bottom:6px;">LuraAxisArray{$(_html_escape(string(T))), 1} · $(length(a)) 项</div>""")
    write(io, """<table style="border-collapse:collapse;width:100%;font-size:13px;"><thead><tr style="background:#eef4fb;color:#15467d;"><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">索引键</th><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">内容</th></tr></thead><tbody>""")
    for (k, v) in zip(ks, a.data)
        val_s = if v isa LuraVar
            u = v.unit === nothing ? "" : " [$(v.unit)]"
            "$(v.name)$(u) = $(v.val)"
        elseif v isa LuraParam
            u = v.unit === nothing ? "" : " [$(v.unit)]"
            "$(v.name) = $(v.val)$(u)"
        else
            string(v)
        end
        write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;color:#15467d;">$(_html_escape(repr(k)))</td><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(val_s))</td></tr>""")
    end
    write(io, "</tbody></table></div>")
end

function _axis_cell_str(v)::String
    if v isa LuraVar
        return "$(v.name)=$(Printf.@sprintf("%.6g", v.val))"
    elseif v isa LuraParam
        return "$(v.name)=$(Printf.@sprintf("%.6g", v.val))"
    elseif v isa AbstractFloat
        return Printf.@sprintf("%.6g", v)
    else
        return string(v)
    end
end

function Base.show(io::IO, ::MIME"text/plain", a::LuraAxisArray{T,2}) where {T}
    rks, cks = a.axes_keys[1], a.axes_keys[2]
    nr, nc = size(a.data)
    println(io, "$(nr)×$(nc) LuraAxisArray{$(T), 2} (行: $(join(repr.(rks), ", ")) | 列: $(join(repr.(cks), ", "))):")
    sr, sc = min(nr, 12), min(nc, 8)
    row_lbls = [repr(rks[i]) for i in 1:sr]
    col_lbls = [repr(cks[j]) for j in 1:sc]
    cells = [_axis_cell_str(a.data[i, j]) for i in 1:sr, j in 1:sc]
    rw = maximum(length, row_lbls; init=4)
    cws = [max(length(col_lbls[j]), maximum(length(cells[i, j]) for i in 1:sr; init=4)) for j in 1:sc]
    print(io, "  ", rpad("", rw))
    for j in 1:sc
        print(io, " | ", lpad(col_lbls[j], cws[j]))
    end
    println(io)
    for i in 1:sr
        print(io, "  ", rpad(row_lbls[i], rw))
        for j in 1:sc
            print(io, " | ", lpad(cells[i, j], cws[j]))
        end
        println(io)
    end
    (nr > sr || nc > sc) && println(io, "  ... 其余行列已省略")
end

function Base.show(io::IO, ::MIME"text/html", a::LuraAxisArray{T,2}) where {T}
    rks, cks = a.axes_keys[1], a.axes_keys[2]
    nr, nc = size(a.data)
    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:8px;padding:10px 14px;background:#fff;max-width:780px;overflow-x:auto;">""")
    write(io, """<div style="font-weight:700;color:#15467d;font-size:13.5px;margin-bottom:6px;">LuraAxisArray{$(_html_escape(string(T))), 2} · $(nr)×$(nc)</div>""")
    write(io, """<table style="border-collapse:collapse;width:100%;font-size:12.5px;"><thead><tr style="background:#eef4fb;color:#15467d;"><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">行 \\ 列</th>""")
    for ck in cks
        write(io, """<th style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(repr(ck)))</th>""")
    end
    write(io, "</tr></thead><tbody>")
    for (i, rk) in enumerate(rks)
        write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;color:#15467d;font-weight:600;">$(_html_escape(repr(rk)))</td>""")
        for j in 1:nc
            write(io, """<td style="text-align:right;padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(_axis_cell_str(a.data[i, j])))</td>""")
        end
        write(io, "</tr>")
    end
    write(io, "</tbody></table></div>")
end

function Base.show(io::IO, ::MIME"text/plain", a::LuraAxisArray{T,N}) where {T,N}
    dims_str = join(size(a.data), "×")
    axes_desc = join(["第$(d)维: $(join(repr.(a.axes_keys[d]), ", "))" for d in 1:N], " | ")
    println(io, "$(dims_str) LuraAxisArray{$(T), $(N)} ($(axes_desc)):")
    cis = collect(CartesianIndices(a.data))
    shown = min(length(cis), 24)
    for idx in 1:shown
        ci = cis[idx]
        kt = ntuple(d -> a.axes_keys[d][ci[d]], N)
        println(io, "  $(repr(kt)) => $(_axis_cell_str(a.data[ci]))")
    end
    length(cis) > shown && println(io, "  ... 其余 $(length(cis) - shown) 项省略")
end

function Base.show(io::IO, ::MIME"text/html", a::LuraAxisArray{T,N}) where {T,N}
    dims_str = join(size(a.data), "×")
    cis = collect(CartesianIndices(a.data))
    shown = min(length(cis), 30)
    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:8px;padding:10px 14px;background:#fff;max-width:780px;overflow-x:auto;">""")
    write(io, """<div style="font-weight:700;color:#15467d;font-size:13.5px;margin-bottom:6px;">LuraAxisArray{$(_html_escape(string(T))), $(N)} · $(dims_str)</div>""")
    write(io, """<table style="border-collapse:collapse;width:100%;font-size:12.5px;"><thead><tr style="background:#eef4fb;color:#15467d;"><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">多维索引键</th><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">内容</th></tr></thead><tbody>""")
    for idx in 1:shown
        ci = cis[idx]
        kt = ntuple(d -> a.axes_keys[d][ci[d]], N)
        write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;color:#15467d;">$(_html_escape(repr(kt)))</td><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(_axis_cell_str(a.data[ci])))</td></tr>""")
    end
    write(io, "</tbody></table>")
    if length(cis) > shown
        write(io, """<div style="font-size:12px;color:#64748b;margin-top:4px;">... 其余 $(length(cis) - shown) 项已省略</div>""")
    end
    write(io, "</div>")
end

# ---------------------------------------------------------------------------
# Model 终端与 HTML 展示
# ---------------------------------------------------------------------------

function Base.show(io::IO, m::Model)
    mode = _infer_mode(m)
    blabel = backend_label(m.backend)
    dof = length(m.vars) - count(e -> e.op == "=", m.eqs)
    solved_tag = m.last_result === nothing ? "未求解" :
                 (m.last_result.ok ? Printf.@sprintf("✓ 已求解 %.2f ms", m.last_result.elapsed_ms) : "✗ 求解失败")
    tag_color = m.last_result === nothing ? :yellow : (m.last_result.ok ? :green : :red)
    printstyled(io, "Lura.Model \"$(m.name)\""; bold=true, color=:cyan)
    print(io, " [")
    printstyled(io, solved_tag; bold=true, color=tag_color)
    print(io, " | DOF=$(dof)] ($(mode) · $(_mode_label(mode)) | $(blabel) | $(length(m.params)) 参数, $(length(m.vars)) 变量, $(length(m.eqs)) 方程)\n")
    if !isempty(m.params)
        println(io, "  参数:")
        shown_p = min(length(m.params), 20)
        for i in 1:shown_p
            p = m.params[i]
            u = p.unit === nothing ? "" : " [$(p.unit)]"
            println(io, "    $(p.name) = $(p.val)$(u)")
        end
        length(m.params) > shown_p && println(io, "    ... 其余 $(length(m.params) - shown_p) 个参数省略")
    end
    if !isempty(m.vars)
        println(io, "  变量:")
        shown_v = min(length(m.vars), 20)
        for i in 1:shown_v
            v = m.vars[i]
            rng = (v.lb !== nothing || v.ub !== nothing) ? " ∈ [$(v.lb === nothing ? "-∞" : v.lb), $(v.ub === nothing ? "+∞" : v.ub)]" : ""
            u = v.unit === nothing ? "" : " [$(v.unit)]"
            tr_str = isempty(v.trajectory) ? "" : ", 轨迹=$(length(v.trajectory))点"
            println(io, "    $(v.name)$(u)$(rng)  (初值=$(v.init), 当前值=$(v.val)$(tr_str))")
        end
        length(m.vars) > shown_v && println(io, "    ... 其余 $(length(m.vars) - shown_v) 个变量省略")
    end
    if !isempty(m.eqs)
        println(io, "  方程:")
        shown_e = min(length(m.eqs), 20)
        for i in 1:shown_e
            eq = m.eqs[i]
            en = eq.name === nothing ? "e$(i)" : eq.name
            println(io, "    $(en): $(display_expr(eq.lhs)) $(eq.op) $(display_expr(eq.rhs))")
        end
        length(m.eqs) > shown_e && println(io, "    ... 其余 $(length(m.eqs) - shown_e) 条方程省略")
    end
    if m.objective !== nothing
        sense, node = m.objective
        println(io, "  目标: $(sense == :max ? "最大化" : "最小化") $(display_expr(node))")
    end
    if !isempty(m.tasks)
        println(io, "  显式任务:")
        for t in m.tasks
            println(io, "    - $(t)")
        end
    end
end

function Base.show(io::IO, ::MIME"text/html", m::Model)
    mode = _infer_mode(m)
    blabel = m.backend isa RemoteBackend ? "远程集群 ($(_html_escape(m.backend.url)))" : "本地内核"
    n_eq_only = count(e -> e.op == "=", m.eqs)
    dof = length(m.vars) - n_eq_only
    status_html = if m.last_result === nothing
        """<span style="background:#fef3c7;color:#92400e;padding:2px 8px;border-radius:999px;font-size:12px;">待求解</span>"""
    elseif m.last_result.ok
        ms_s = Printf.@sprintf("%.2f ms", m.last_result.elapsed_ms)
        """<span style="background:#dcfce7;color:#166534;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✓ 已求解 ($(ms_s))</span>"""
    else
        """<span style="background:#fee2e2;color:#991b1b;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✗ 求解失败</span>"""
    end
    dof_html = """<span style="background:#f1f5f9;color:#334155;padding:2px 8px;border-radius:999px;font-size:12px;">DOF=$(dof)</span>"""

    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:10px;padding:14px 18px;background:#fff;max-width:780px;">""")
    write(io, """<div style="display:flex;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:10px;"><span style="font-weight:700;color:#15467d;font-size:15px;">Lura.Model · $(_html_escape(m.name))</span>$(status_html)$(dof_html)<span style="font-weight:400;color:#5a6778;font-size:13px;">($(mode) · $(_mode_label(mode)) | $(blabel) | $(length(m.params)) 参数, $(length(m.vars)) 变量, $(length(m.eqs)) 方程)</span></div>""")

    if !isempty(m.params)
        write(io, """<div style="font-size:12.5px;color:#5a6778;margin-bottom:4px;">参数</div><table style="border-collapse:collapse;width:100%;font-size:13px;margin-bottom:10px;"><thead><tr style="background:#f8fafc;color:#334155;"><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">参数</th><th style="text-align:center;padding:5px 8px;border:1px solid #dde4ee;">单位</th><th style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">数值</th></tr></thead><tbody>""")
        for p in m.params[1:min(length(m.params), 20)]
            u_s = p.unit === nothing ? "—" : _html_escape(p.unit)
            write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(p.name))</td><td style="text-align:center;padding:4px 8px;border:1px solid #dde4ee;color:#475569;">$(u_s)</td><td style="text-align:right;padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(p.val)</td></tr>""")
        end
        write(io, "</tbody></table>")
        if length(m.params) > 20
            write(io, """<details style="margin:-6px 0 10px 0;font-size:12.5px;color:#475569;"><summary style="cursor:pointer;">展开其余 $(length(m.params) - 20) 个参数</summary><table style="border-collapse:collapse;width:100%;font-size:13px;margin-top:4px;"><tbody>""")
            for p in m.params[21:end]
                u_s = p.unit === nothing ? "—" : _html_escape(p.unit)
                write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(p.name))</td><td style="text-align:center;padding:4px 8px;border:1px solid #dde4ee;color:#475569;">$(u_s)</td><td style="text-align:right;padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(p.val)</td></tr>""")
            end
            write(io, "</tbody></table></details>")
        end
    end

    if !isempty(m.vars)
        write(io, """<div style="font-size:12.5px;color:#5a6778;margin-bottom:4px;">变量</div><table style="border-collapse:collapse;width:100%;font-size:13px;margin-bottom:10px;"><thead><tr style="background:#eef4fb;color:#15467d;"><th style="text-align:left;padding:6px 8px;border:1px solid #dde4ee;">变量</th><th style="text-align:center;padding:6px 8px;border:1px solid #dde4ee;">单位</th><th style="text-align:right;padding:6px 8px;border:1px solid #dde4ee;">下界</th><th style="text-align:right;padding:6px 8px;border:1px solid #dde4ee;">上界</th><th style="text-align:right;padding:6px 8px;border:1px solid #dde4ee;">当前值</th></tr></thead><tbody>""")
        for v in m.vars[1:min(length(m.vars), 20)]
            lb_s = v.lb === nothing ? "−∞" : string(v.lb)
            ub_s = v.ub === nothing ? "+∞" : string(v.ub)
            u_s = v.unit === nothing ? "—" : _html_escape(v.unit)
            write(io, """<tr><td style="padding:5px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(v.name))</td><td style="text-align:center;padding:5px 8px;border:1px solid #dde4ee;color:#475569;">$(u_s)</td><td style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">$(lb_s)</td><td style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">$(ub_s)</td><td style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;font-family:monospace;font-weight:600;">$(v.val)</td></tr>""")
        end
        write(io, "</tbody></table>")
        if length(m.vars) > 20
            write(io, """<details style="margin:-6px 0 10px 0;font-size:12.5px;color:#475569;"><summary style="cursor:pointer;">展开其余 $(length(m.vars) - 20) 个变量</summary><table style="border-collapse:collapse;width:100%;font-size:13px;margin-top:4px;"><tbody>""")
            for v in m.vars[21:end]
                lb_s = v.lb === nothing ? "−∞" : string(v.lb)
                ub_s = v.ub === nothing ? "+∞" : string(v.ub)
                u_s = v.unit === nothing ? "—" : _html_escape(v.unit)
                write(io, """<tr><td style="padding:5px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(v.name))</td><td style="text-align:center;padding:5px 8px;border:1px solid #dde4ee;color:#475569;">$(u_s)</td><td style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">$(lb_s)</td><td style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">$(ub_s)</td><td style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;font-family:monospace;font-weight:600;">$(v.val)</td></tr>""")
            end
            write(io, "</tbody></table></details>")
        end
    end

    if !isempty(m.eqs) || m.objective !== nothing
        write(io, """<div style="font-size:12.5px;color:#5a6778;margin-bottom:4px;">方程组与目标</div><pre style="margin:0;background:#0f172a;color:#e2e8f0;padding:10px 12px;border-radius:6px;font-size:12.5px;">""")
        for (i, eq) in enumerate(m.eqs[1:min(length(m.eqs), 20)])
            en = eq.name === nothing ? "e$(i)" : eq.name
            write(io, _html_escape("$(en): $(display_expr(eq.lhs)) $(eq.op) $(display_expr(eq.rhs))\n"))
        end
        if length(m.eqs) > 20
            write(io, _html_escape("... 其余 $(length(m.eqs) - 20) 条方程见下方折叠区\n"))
        end
        if m.objective !== nothing
            sense, node = m.objective
            write(io, _html_escape("$(sense == :max ? "maximize" : "minimize") $(display_expr(node))\n"))
        end
        write(io, "</pre>")
        if length(m.eqs) > 20
            write(io, """<details style="margin-top:6px;font-size:12.5px;color:#475569;"><summary style="cursor:pointer;">展开其余 $(length(m.eqs) - 20) 条方程</summary><pre style="margin:4px 0 0 0;background:#0f172a;color:#e2e8f0;padding:10px 12px;border-radius:6px;font-size:12.5px;">""")
            for i in 21:length(m.eqs)
                eq = m.eqs[i]
                en = eq.name === nothing ? "e$(i)" : eq.name
                write(io, _html_escape("$(en): $(display_expr(eq.lhs)) $(eq.op) $(display_expr(eq.rhs))\n"))
            end
            write(io, "</pre></details>")
        end
    end

    if !isempty(m.tasks)
        write(io, """<div style="font-size:12.5px;color:#5a6778;margin:10px 0 4px 0;">显式任务 ($(length(m.tasks)))</div><table style="border-collapse:collapse;width:100%;font-size:12.5px;"><thead><tr style="background:#f8fafc;color:#334155;"><th style="text-align:left;padding:4px 8px;border:1px solid #dde4ee;">任务名</th><th style="text-align:center;padding:4px 8px;border:1px solid #dde4ee;">类型</th><th style="text-align:left;padding:4px 8px;border:1px solid #dde4ee;">配置</th></tr></thead><tbody>""")
        for t in m.tasks
            cfg = t.kind == :simulate ? "tspan=$(t.tspan) s, dt=$(t.dt) s" : "—"
            write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(t.name))</td><td style="text-align:center;padding:4px 8px;border:1px solid #dde4ee;">$(_mode_label(t.kind))</td><td style="padding:4px 8px;border:1px solid #dde4ee;color:#475569;">$(_html_escape(cfg))</td></tr>""")
        end
        write(io, "</tbody></table>")
    end

    write(io, "</div>")
end

# ---------------------------------------------------------------------------
# CheckReport / ResidualTable / SolveResult 展示（REPL + HTML）
# ---------------------------------------------------------------------------

function Base.show(io::IO, r::CheckReport)
    status = r.ok ? "通过" : "未通过"
    printstyled(io, "Lura.CheckReport"; bold=true, color=:cyan)
    print(io, " [")
    printstyled(io, status; bold=true, color=(r.ok ? :green : :red))
    println(io, "] (模式=$(r.mode) · $(_mode_label(r.mode)) | 参数=$(r.n_params), 变量=$(r.n_vars), 等式=$(r.n_eqs), 不等式=$(r.n_ineqs), 边界=$(r.n_bounds), 自由度 DOF=$(r.dof))")
    println(io, "  内核校验: $(r.kernel_ok ? "通过" : "失败") ($(r.kernel_message))")
    if !isempty(r.warnings)
        println(io, "  预警 ($(length(r.warnings))):")
        for w in r.warnings
            print(io, "    ")
            printstyled(io, "!"; bold=true, color=:yellow)
            println(io, " $(w)")
        end
    end
    if !isempty(r.errors)
        println(io, "  错误 ($(length(r.errors))):")
        for e in r.errors
            print(io, "    ")
            printstyled(io, "✗"; bold=true, color=:red)
            println(io, " $(e)")
        end
    end
end

function Base.show(io::IO, ::MIME"text/html", r::CheckReport)
    badge = r.ok ? """<span style="background:#dcfce7;color:#166534;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✓ 预检通过</span>""" :
                   """<span style="background:#fee2e2;color:#991b1b;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✗ 预检未通过</span>"""
    k_badge = r.kernel_ok ? """<span style="color:#166534;font-weight:600;">通过</span>""" :
                            """<span style="color:#991b1b;font-weight:600;">失败</span>"""
    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:10px;padding:12px 16px;background:#fff;max-width:760px;">""")
    write(io, """<div style="display:flex;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:8px;"><span style="font-weight:700;color:#15467d;font-size:14px;">Lura.CheckReport</span>$(badge)<span style="font-size:12.5px;color:#5a6778;">($(r.mode) · $(_mode_label(r.mode)) | 自由度 DOF=$(r.dof))</span></div>""")
    write(io, """<div style="font-size:12.5px;color:#334155;margin-bottom:8px;">参数 <strong>$(r.n_params)</strong> · 变量 <strong>$(r.n_vars)</strong> · 等式 <strong>$(r.n_eqs)</strong> · 不等式 <strong>$(r.n_ineqs)</strong> · 边界 <strong>$(r.n_bounds)</strong> · 内核校验：$(k_badge)（<code>$(_html_escape(r.kernel_message))</code>）</div>""")
    if !isempty(r.warnings)
        write(io, """<div style="background:#fffbeb;border:1px solid #fde68a;border-radius:6px;padding:8px 10px;margin-bottom:6px;font-size:12.5px;color:#92400e;"><strong>预警 ($(length(r.warnings)))：</strong><ul style="margin:4px 0 0 18px;padding:0;">""")
        for w in r.warnings
            write(io, "<li>$(_html_escape(w))</li>")
        end
        write(io, "</ul></div>")
    end
    if !isempty(r.errors)
        write(io, """<div style="background:#fef2f2;border:1px solid #fecaca;border-radius:6px;padding:8px 10px;font-size:12.5px;color:#991b1b;"><strong>错误 ($(length(r.errors)))：</strong><ul style="margin:4px 0 0 18px;padding:0;">""")
        for e in r.errors
            write(io, "<li>$(_html_escape(e))</li>")
        end
        write(io, "</ul></div>")
    end
    write(io, "</div>")
end

function Base.show(io::IO, ::MIME"text/markdown", r::CheckReport)
    status = r.ok ? "✓ 预检通过" : "✗ 预检未通过"
    println(io, "### Lura.CheckReport（$(status)）\n")
    println(io, "- **模式**：`$(r.mode)`（$(_mode_label(r.mode))） | **自由度 DOF**：`$(r.dof)`")
    println(io, "- **规模**：$(r.n_params) 参数 · $(r.n_vars) 变量 · $(r.n_eqs) 等式 · $(r.n_ineqs) 不等式 · $(r.n_bounds) 边界")
    println(io, "- **内核校验**：$(r.kernel_ok ? "通过" : "失败")（`$(_md_escape(r.kernel_message))`）")
    if !isempty(r.warnings)
        println(io, "\n**预警 ($(length(r.warnings)))**：")
        for w in r.warnings
            println(io, "- $(w)")
        end
    end
    if !isempty(r.errors)
        println(io, "\n**错误 ($(length(r.errors)))**：")
        for e in r.errors
            println(io, "- $(e)")
        end
    end
end

function Base.show(io::IO, rt::ResidualTable)
    status = rt.all_satisfied ? "全部满足" : "存在超差"
    printstyled(io, "Lura.ResidualTable"; bold=true, color=:cyan)
    print(io, " [")
    printstyled(io, status; bold=true, color=(rt.all_satisfied ? :green : :red))
    Printf.@printf(io, "] (%d 项 | 最大等式残差=%.3e | 最大违约=%.3e | 容差=%.1e)\n",
        length(rt.entries), rt.max_abs_residual, rt.max_violation, rt.atol)
    for e in rt.entries
        mark = e.satisfied ? "✓" : "✗"
        note_s = isempty(e.note) ? "" : "  [$(e.note)]"
        print(io, "  ")
        printstyled(io, mark; bold=true, color=(e.satisfied ? :green : :red))
        Printf.@printf(io, " %-10s | 残差=%+.3e | 违约=%.3e | %s%s\n",
            e.name, e.residual, e.violation, e.expr, note_s)
    end
end

function Base.show(io::IO, ::MIME"text/html", rt::ResidualTable)
    badge = rt.all_satisfied ? """<span style="background:#dcfce7;color:#166534;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✓ 全部满足</span>""" :
                               """<span style="background:#fee2e2;color:#991b1b;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✗ 存在超差</span>"""
    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:10px;padding:12px 16px;background:#fff;max-width:820px;">""")
    Printf.@printf(io, """<div style="display:flex;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:8px;"><span style="font-weight:700;color:#15467d;font-size:14px;">Lura.ResidualTable</span>%s<span style="font-size:12.5px;color:#5a6778;">(%d 项 | 最大等式残差=%.3e | 最大违约=%.3e | 容差=%.1e)</span></div>""",
        badge, length(rt.entries), rt.max_abs_residual, rt.max_violation, rt.atol)
    if !isempty(rt.entries)
        write(io, """<table style="border-collapse:collapse;width:100%;font-size:12.5px;"><thead><tr style="background:#eef4fb;color:#15467d;"><th style="text-align:center;padding:5px 6px;border:1px solid #dde4ee;">状态</th><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">名称</th><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">表达式</th><th style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">残差</th><th style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">违约</th><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">备注</th></tr></thead><tbody>""")
        for e in rt.entries
            mark_html = e.satisfied ? """<span style="color:#166534;font-weight:700;">✓</span>""" :
                                      """<span style="color:#991b1b;font-weight:700;">✗</span>"""
            res_s = Printf.@sprintf("%+.3e", e.residual)
            viol_s = Printf.@sprintf("%.3e", e.violation)
            note_s = isempty(e.note) ? "—" : _html_escape(e.note)
            write(io, """<tr><td style="text-align:center;padding:4px 6px;border:1px solid #dde4ee;">$(mark_html)</td><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(e.name))</td><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(e.expr))</td><td style="text-align:right;padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(res_s)</td><td style="text-align:right;padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(viol_s)</td><td style="padding:4px 8px;border:1px solid #dde4ee;color:#475569;">$(note_s)</td></tr>""")
        end
        write(io, "</tbody></table>")
    end
    write(io, "</div>")
end

function Base.show(io::IO, ::MIME"text/markdown", rt::ResidualTable)
    status = rt.all_satisfied ? "✓ 全部满足" : "✗ 存在超差"
    Printf.@printf(io, "### Lura.ResidualTable（%s | 最大等式残差 `%.3e` | 最大违约 `%.3e`）\n\n", status, rt.max_abs_residual, rt.max_violation)
    println(io, "| 状态 | 名称 | 表达式 | 残差 | 违约 | 备注 |")
    println(io, "|:---:|:---|:---|---:|---:|:---|")
    for e in rt.entries
        mark = e.satisfied ? "✓" : "✗"
        note_s = isempty(e.note) ? "—" : _md_escape(e.note)
        Printf.@printf(io, "| %s | `%s` | `%s` | `%+.3e` | `%.3e` | %s |\n", mark, _md_escape(e.name), _md_escape(e.expr), e.residual, e.violation, note_s)
    end
end

function Base.show(io::IO, ::MIME"text/markdown", res::SolveResult)
    status = res.ok ? "✓ 成功" : "✗ 失败"
    Printf.@printf(io, "### Lura.SolveResult（%s | `%s` · %s | %.2f ms）\n\n",
        status, String(res.mode), _mode_label(res.mode), res.elapsed_ms)
    if res.objective !== nothing
        Printf.@printf(io, "- **目标函数值**：`%.8g`\n", res.objective)
    end
    if !isempty(res.times)
        Printf.@printf(io, "- **仿真轨迹**：%d 点（`t ∈ [%.6g, %.6g] s`）\n",
            length(res.times), res.times[1], res.times[end])
    end
    if !isempty(res.values)
        println(io)
        println(io, "| 变量 | 求解值 | 单位 | 轨迹趋势 |")
        println(io, "|:---|---:|:---:|:---|")
        for k in sort!(collect(keys(res.values)))
            u = get(res.units, k, "—")
            tr_s = if haskey(res.trajectories, k) && length(res.trajectories[k]) >= 2
                tr = res.trajectories[k]
                Printf.@sprintf("`%s` (%.4g → %.4g)", _sparkline(tr; width=12), tr[1], tr[end])
            else
                "—"
            end
            Printf.@printf(io, "| `%s` | `%.8g` | %s | %s |\n", _md_escape(k), res.values[k], _md_escape(u), tr_s)
        end
    end
end

function Base.show(io::IO, res::SolveResult)
    status = res.ok ? "✓ 成功" : "✗ 失败"
    printstyled(io, "Lura.SolveResult"; bold=true, color=:cyan)
    print(io, " (")
    printstyled(io, status; bold=true, color=(res.ok ? :green : :red))
    println(io, " | $(res.mode) · $(_mode_label(res.mode)) | $(res.backend) | task=$(res.task) | $(Printf.@sprintf("%.2f", res.elapsed_ms)) ms)")
    if !isempty(res.times)
        println(io, "  仿真轨迹: $(length(res.times)) 个时间点 (t ∈ [$(Printf.@sprintf("%.6g", res.times[1])), $(Printf.@sprintf("%.6g", res.times[end]))] s)")
    end
    if res.objective !== nothing
        println(io, "  目标函数值: $(Printf.@sprintf("%.8g", res.objective))")
    end
    if !isempty(res.values)
        println(io, "  求解结果 ($(length(res.values)) 个变量):")
        ks = sort!(collect(keys(res.values)))
        shown = min(length(ks), 20)
        for i in 1:shown
            k = ks[i]
            u = haskey(res.units, k) ? " [$(res.units[k])]" : ""
            traj_note = ""
            if haskey(res.trajectories, k) && length(res.trajectories[k]) >= 2
                tr = res.trajectories[k]
                lo, hi = extrema(tr)
                spark = _sparkline(tr)
                spark_s = isempty(spark) ? "" : " $(spark)"
                traj_note = Printf.@sprintf("  (轨迹: %.6g → %.6g, 范围 %.6g .. %.6g%s)", tr[1], tr[end], lo, hi, spark_s)
            end
            println(io, "    $(k) = $(Printf.@sprintf("%.8g", res.values[k]))$(u)$(traj_note)")
        end
        if length(ks) > shown
            println(io, "    ... 其余 $(length(ks) - shown) 个变量省略（可通过 sol[\"变量名\"] 或 value(x) 查询）")
        end
    end
end

function Base.show(io::IO, ::MIME"text/html", res::SolveResult)
    badge = res.ok ? """<span style="background:#dcfce7;color:#166534;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✓ 求解成功</span>""" :
                     """<span style="background:#fee2e2;color:#991b1b;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;">✗ 求解失败</span>"""
    write(io, """<div style="font-family:sans-serif;border:1px solid #d4e3f5;border-radius:10px;padding:12px 16px;background:#fff;max-width:780px;">""")
    Printf.@printf(io, """<div style="display:flex;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:8px;"><span style="font-weight:700;color:#15467d;font-size:14px;">Lura.SolveResult</span>%s<span style="font-weight:400;color:#5a6778;font-size:12.5px;">(%s · %s | %s | task=%s | %.2f ms)</span></div>""",
        badge, _html_escape(string(res.mode)), _mode_label(res.mode), _html_escape(res.backend), _html_escape(res.task), res.elapsed_ms)
    if !isempty(res.times)
        t0_s = Printf.@sprintf("%.6g", res.times[1])
        t1_s = Printf.@sprintf("%.6g", res.times[end])
        write(io, """<div style="font-size:13px;margin-bottom:8px;color:#334155;"><strong>仿真轨迹：</strong>$(length(res.times)) 个时间点（<code>t ∈ [$(t0_s), $(t1_s)] s</code>）</div>""")
    end
    if res.objective !== nothing
        obj_s = Printf.@sprintf("%.8g", res.objective)
        write(io, """<div style="font-size:13px;margin-bottom:8px;color:#15467d;"><strong>目标函数值：</strong><code style="font-family:monospace;background:#eef4fb;padding:2px 6px;border-radius:4px;">$(obj_s)</code></div>""")
    end
    if !isempty(res.values)
        has_units = !isempty(res.units)
        has_traj = any(k -> haskey(res.trajectories, k) && length(res.trajectories[k]) >= 2, keys(res.values))
        unit_th = has_units ? """<th style="text-align:center;padding:5px 8px;border:1px solid #dde4ee;">单位</th>""" : ""
        traj_th = has_traj ? """<th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">轨迹摘要 (初值 → 终值 | 范围)</th>""" : ""
        write(io, """<table style="border-collapse:collapse;width:100%;font-size:13px;"><thead><tr style="background:#eef4fb;color:#15467d;"><th style="text-align:left;padding:5px 8px;border:1px solid #dde4ee;">变量</th><th style="text-align:right;padding:5px 8px;border:1px solid #dde4ee;">求解值</th>$(unit_th)$(traj_th)</tr></thead><tbody>""")
        for k in sort!(collect(keys(res.values)))
            v_s = Printf.@sprintf("%.8g", res.values[k])
            unit_td = has_units ? """<td style="text-align:center;padding:4px 8px;border:1px solid #dde4ee;color:#475569;">$(haskey(res.units, k) ? _html_escape(res.units[k]) : "—")</td>""" : ""
            traj_td = if has_traj
                if haskey(res.trajectories, k) && length(res.trajectories[k]) >= 2
                    tr = res.trajectories[k]
                    lo, hi = extrema(tr)
                    spark = _sparkline(tr)
                    s_tr = Printf.@sprintf("%.6g → %.6g [%.6g .. %.6g] %s", tr[1], tr[end], lo, hi, spark)
                    """<td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;color:#475569;font-size:12px;">$(_html_escape(strip(s_tr)))</td>"""
                else
                    """<td style="padding:4px 8px;border:1px solid #dde4ee;color:#94a3b8;">—</td>"""
                end
            else
                ""
            end
            write(io, """<tr><td style="padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;">$(_html_escape(k))</td><td style="text-align:right;padding:4px 8px;border:1px solid #dde4ee;font-family:monospace;font-weight:600;">$(v_s)</td>$(unit_td)$(traj_td)</tr>""")
        end
        write(io, "</tbody></table>")
    end
    write(io, "</div>")
end

# ---------------------------------------------------------------------------
# LaTeX 数学公式渲染（Jupyter / Pluto / Quarto 原生支持）
# ---------------------------------------------------------------------------

const _LATEX_GREEK = Dict{Char,String}(
    'α' => "\\alpha", 'β' => "\\beta", 'γ' => "\\gamma", 'δ' => "\\delta", 'ε' => "\\varepsilon", 'ϵ' => "\\epsilon",
    'ζ' => "\\zeta", 'η' => "\\eta", 'θ' => "\\theta", 'ϑ' => "\\vartheta", 'ι' => "\\iota", 'κ' => "\\kappa",
    'λ' => "\\lambda", 'μ' => "\\mu", 'ν' => "\\nu", 'ξ' => "\\xi", 'π' => "\\pi",
    'ρ' => "\\rho", 'ϱ' => "\\varrho", 'σ' => "\\sigma", 'τ' => "\\tau", 'υ' => "\\upsilon", 'φ' => "\\phi", 'ϕ' => "\\varphi",
    'χ' => "\\chi", 'ψ' => "\\psi", 'ω' => "\\omega",
    'Α' => "A", 'Β' => "B", 'Γ' => "\\Gamma", 'Δ' => "\\Delta", 'Θ' => "\\Theta",
    'Λ' => "\\Lambda", 'Π' => "\\Pi", 'Σ' => "\\Sigma", 'Φ' => "\\Phi", 'Ψ' => "\\Psi", 'Ω' => "\\Omega",
)

function _latex_replace_greek(s::AbstractString)::String
    io = IOBuffer()
    for c in s
        if haskey(_LATEX_GREEK, c)
            write(io, _LATEX_GREEK[c])
        else
            write(io, c)
        end
    end
    return String(take!(io))
end

function _latex_ident(name::AbstractString)::String
    s = String(name)
    # 防止双重下标（如 P_g[1] -> {P_g}_{1}，P_gen_1[1] -> {P_{\mathrm{gen\_1}}}_{1}，避免非法 LaTeX Double subscript）
    m = match(r"^([^\[]+)\[([^\]]+)\]$", s)
    if m !== nothing
        base = _latex_ident(m.captures[1])
        idx = replace(strip(String(m.captures[2])), "_" => "\\_")
        return occursin('_', base) ? "{$(base)}_{$(idx)}" : "$(base)_{$(idx)}"
    end
    n_under = count(==('_'), s)
    if n_under >= 2 && !startswith(s, "_")
        pos = findfirst('_', s)
        head = _latex_replace_greek(s[1:prevind(s, pos)])
        tail = replace(_latex_replace_greek(s[nextind(s, pos):end]), "_" => "\\_")
        return "$(head)_{\\mathrm{$(tail)}}"
    elseif n_under == 1 && !startswith(s, "_")
        pos = findfirst('_', s)
        head = _latex_replace_greek(s[1:prevind(s, pos)])
        tail_raw = s[nextind(s, pos):end]
        if length(tail_raw) > 1
            return "$(head)_{\\mathrm{$(_latex_replace_greek(tail_raw))}}"
        else
            return "$(head)_$(_latex_replace_greek(tail_raw))"
        end
    end
    return replace(_latex_replace_greek(s), "_" => "\\_")
end

latex_expr(c::LuraConst) = string(c.val)
latex_expr(p::LuraParam) = _latex_ident(p.name)
latex_expr(v::LuraVar) = _latex_ident(v.name)
latex_expr(w::LuraNode) = latex_expr(w.node)
function latex_expr(r::LuraRawExpr)::String
    s = replace(r.code, r"\bder\(([A-Za-z_][A-Za-z0-9_]*)\)" => s"\\frac{d\1}{dt}")
    s = replace(s, " * " => " \\cdot ")
    return s
end

function latex_expr(u::LuraUnary)::String
    a = latex_expr(u.arg)
    if u.op === :-
        return _latex_prec(u.arg) < 2 ? "-\\left($(a)\\right)" : "(-$(a))"
    end
    u.op === :der && return "\\frac{d$(a)}{dt}"
    u.op === :sqrt && return "\\sqrt{$(a)}"
    u.op === :abs && return "\\left|$(a)\\right|"
    return "\\$(u.op)\\left($(a)\\right)"
end

function _latex_prec(node::AbstractLuraNode)::Int
    node isa LuraBinary || return 4
    node.op in (:+, :-) && return 1
    node.op in (:*, :/) && return 2
    node.op === :^ && return 3
    return 4
end

function _latex_wrap(node::AbstractLuraNode, need_paren::Bool)::String
    s = latex_expr(node)
    return need_paren ? "\\left($(s)\\right)" : s
end

function latex_expr(b::LuraBinary)::String
    if b.op === :+
        return "$(latex_expr(b.lhs)) + $(latex_expr(b.rhs))"
    elseif b.op === :-
        r_paren = b.rhs isa LuraBinary && b.rhs.op in (:+, :-)
        return "$(latex_expr(b.lhs)) - $(_latex_wrap(b.rhs, r_paren))"
    elseif b.op === :*
        l_paren = _latex_prec(b.lhs) < 2
        r_paren = _latex_prec(b.rhs) < 2
        return "$(_latex_wrap(b.lhs, l_paren)) \\cdot $(_latex_wrap(b.rhs, r_paren))"
    elseif b.op === :/
        return "\\frac{$(latex_expr(b.lhs))}{$(latex_expr(b.rhs))}"
    elseif b.op === :^
        l_paren = b.lhs isa LuraBinary || (b.lhs isa LuraUnary && b.lhs.op === :-)
        return "$(_latex_wrap(b.lhs, l_paren))^{$(latex_expr(b.rhs))}"
    end
    return "\\$(b.op)\\left($(latex_expr(b.lhs)), $(latex_expr(b.rhs))\\right)"
end

function latex_expr(p::LuraPropsCall)::String
    return "$(p.prop)_{\\mathrm{$(p.fluid)}}($(latex_expr(p.arg1)), $(latex_expr(p.arg2)))"
end

function _latex_op(op::AbstractString)::String
    op == "<=" && return "\\le"
    op == ">=" && return "\\ge"
    return "="
end

function Base.show(io::IO, ::MIME"text/latex", node::AbstractLuraNode)
    print(io, "\$\$", latex_expr(node), "\$\$")
end

function Base.show(io::IO, ::MIME"text/latex", eq::LuraEq)
    print(io, "\$\$", latex_expr(eq.lhs), " ", _latex_op(eq.op), " ", latex_expr(eq.rhs), "\$\$")
end

function Base.show(io::IO, ::MIME"text/latex", m::Model)
    println(io, "\$\$\\begin{aligned}")
    if m.objective !== nothing
        sense, node = m.objective
        kw = sense == :max ? "\\max" : "\\min"
        println(io, "$(kw) \\quad & $(latex_expr(node)) \\\\")
    end
    for (i, eq) in enumerate(m.eqs)
        prefix = (m.objective !== nothing && i == 1) ? "\\text{s.t.} \\quad & " : "& "
        println(io, "$(prefix)$(latex_expr(eq.lhs)) $(_latex_op(eq.op)) $(latex_expr(eq.rhs)) \\\\")
    end
    for v in m.vars
        if v.lb !== nothing && v.ub !== nothing
            println(io, "& $(v.lb) \\le $(_latex_ident(v.name)) \\le $(v.ub) \\\\")
        elseif v.lb !== nothing
            println(io, "& $(_latex_ident(v.name)) \\ge $(v.lb) \\\\")
        elseif v.ub !== nothing
            println(io, "& $(_latex_ident(v.name)) \\le $(v.ub) \\\\")
        end
    end
    print(io, "\\end{aligned}\$\$")
end

function Base.show(io::IO, ::MIME"text/latex", res::SolveResult)
    println(io, "\$\$\\begin{aligned}")
    if res.objective !== nothing
        Printf.@printf(io, "J^* &= %.8g \\\\\n", res.objective)
    end
    for k in sort!(collect(keys(res.values)))
        u_tex = haskey(res.units, k) ? "\\,\\mathrm{$(res.units[k])}" : ""
        Printf.@printf(io, "%s &= %.8g%s \\\\\n", _latex_ident(k), res.values[k], u_tex)
    end
    print(io, "\\end{aligned}\$\$")
end
