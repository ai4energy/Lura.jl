# 零外部依赖 JSON 序列化与解析器（严格边界检查 + 清晰中文报错）

function _json_escape(io::IO, s::AbstractString)
    write(io, '"')
    for c in s
        if c == '"'
            write(io, "\\\"")
        elseif c == '\\'
            write(io, "\\\\")
        elseif c == '\b'
            write(io, "\\b")
        elseif c == '\f'
            write(io, "\\f")
        elseif c == '\n'
            write(io, "\\n")
        elseif c == '\r'
            write(io, "\\r")
        elseif c == '\t'
            write(io, "\\t")
        elseif UInt32(c) < 0x20
            Printf.@printf(io, "\\u%04x", UInt32(c))
        else
            write(io, c)
        end
    end
    write(io, '"')
end

function _json_write(io::IO, v)
    if v === nothing || v === missing
        write(io, "null")
    elseif v isa Bool
        write(io, v ? "true" : "false")
    elseif v isa Integer
        print(io, v)
    elseif v isa AbstractFloat
        if isfinite(v)
            print(io, Float64(v))
        else
            write(io, "null")
        end
    elseif v isa Real
        fv = Float64(v)
        isfinite(fv) ? print(io, fv) : write(io, "null")
    elseif v isa AbstractString || v isa Symbol
        _json_escape(io, String(v))
    elseif v isa AbstractVector || v isa Tuple
        write(io, '[')
        for (i, x) in enumerate(v)
            i > 1 && write(io, ',')
            _json_write(io, x)
        end
        write(io, ']')
    elseif v isa AbstractDict
        write(io, '{')
        first = true
        for (k, val) in v
            first || write(io, ',')
            first = false
            _json_escape(io, String(k))
            write(io, ':')
            _json_write(io, val)
        end
        write(io, '}')
    elseif v isa NamedTuple
        write(io, '{')
        for (i, k) in enumerate(keys(v))
            i > 1 && write(io, ',')
            _json_escape(io, String(k))
            write(io, ':')
            _json_write(io, v[k])
        end
        write(io, '}')
    else
        _json_escape(io, string(v))
    end
end

function _json_stringify(v)::String
    io = IOBuffer()
    _json_write(io, v)
    return String(take!(io))
end

const _JSON_MAX_DEPTH = 128

mutable struct _JsonParser
    buf::Vector{UInt8}
    pos::Int
    depth::Int
end

@inline function _skip_ws!(p::_JsonParser)
    n = length(p.buf)
    while p.pos <= n
        b = p.buf[p.pos]
        if b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d
            p.pos += 1
        else
            break
        end
    end
end

function _parse_hex4(p::_JsonParser)::UInt32
    p.pos + 3 <= length(p.buf) || error("JSON \\u 转义序列不完整")
    hex = String(p.buf[p.pos:p.pos+3])
    p.pos += 4
    return parse(UInt32, hex; base=16)
end

function _parse_string!(p::_JsonParser)::String
    p.pos <= length(p.buf) && p.buf[p.pos] == UInt8('"') || error("JSON 期望字符串起始引号")
    p.pos += 1
    io = IOBuffer()
    n = length(p.buf)
    while p.pos <= n
        b = p.buf[p.pos]
        if b == UInt8('"')
            p.pos += 1
            return String(take!(io))
        elseif b == UInt8('\\')
            p.pos += 1
            p.pos <= n || error("JSON 字符串转义提前结束")
            esc = p.buf[p.pos]
            p.pos += 1
            if esc == UInt8('"')
                write(io, '"')
            elseif esc == UInt8('\\')
                write(io, '\\')
            elseif esc == UInt8('/')
                write(io, '/')
            elseif esc == UInt8('b')
                write(io, '\b')
            elseif esc == UInt8('f')
                write(io, '\f')
            elseif esc == UInt8('n')
                write(io, '\n')
            elseif esc == UInt8('r')
                write(io, '\r')
            elseif esc == UInt8('t')
                write(io, '\t')
            elseif esc == UInt8('u')
                cp = _parse_hex4(p)
                if 0xd800 <= cp <= 0xdbff
                    (p.pos + 5 <= n && p.buf[p.pos] == UInt8('\\') && p.buf[p.pos+1] == UInt8('u')) ||
                        error("JSON 字符串包含未配对的高代理码位 \\u$(uppercase(string(cp; base=16, pad=4)))")
                    p.pos += 2
                    low = _parse_hex4(p)
                    (0xdc00 <= low <= 0xdfff) ||
                        error("JSON 字符串高代理后缺少合法低代理码位：\\u$(uppercase(string(low; base=16, pad=4)))")
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00)
                elseif 0xdc00 <= cp <= 0xdfff
                    error("JSON 字符串包含孤立低代理码位 \\u$(uppercase(string(cp; base=16, pad=4)))")
                end
                write(io, Char(cp))
            else
                error("JSON 非法转义字符: \\$(Char(esc))")
            end
        elseif b < 0x20
            error("JSON 字符串中不允许出现未转义控制字符 (0x$(uppercase(string(b; base=16, pad=2))))")
        else
            write(io, b)
            p.pos += 1
        end
    end
    error("JSON 字符串未闭合")
end

function _parse_number!(p::_JsonParser)
    start = p.pos
    n = length(p.buf)
    is_float = false
    p.pos <= n || error("JSON 数字提前结束（位置 $(start)）")
    # RFC 8259 严格数字词法：禁止前导 `+`、重复 `-`、前导零与截断指数
    if p.buf[p.pos] == UInt8('-')
        p.pos += 1
        p.pos <= n || error("JSON 数字格式非法：负号后缺少数字（位置 $(start)）")
    end
    b0 = p.buf[p.pos]
    if b0 == UInt8('0')
        p.pos += 1
        if p.pos <= n && (UInt8('0') <= p.buf[p.pos] <= UInt8('9'))
            error("JSON 数字格式非法：不允许前导零（位置 $(start)）")
        end
    elseif UInt8('1') <= b0 <= UInt8('9')
        p.pos += 1
        while p.pos <= n && (UInt8('0') <= p.buf[p.pos] <= UInt8('9'))
            p.pos += 1
        end
    else
        error("JSON 数字格式非法：期望数字字符，收到 '$(Char(b0))'（位置 $(start)）")
    end
    if p.pos <= n && p.buf[p.pos] == UInt8('.')
        is_float = true
        p.pos += 1
        (p.pos <= n && UInt8('0') <= p.buf[p.pos] <= UInt8('9')) ||
            error("JSON 数字格式非法：小数点后缺少数字（位置 $(start)）")
        while p.pos <= n && (UInt8('0') <= p.buf[p.pos] <= UInt8('9'))
            p.pos += 1
        end
    end
    if p.pos <= n && (p.buf[p.pos] == UInt8('e') || p.buf[p.pos] == UInt8('E'))
        is_float = true
        p.pos += 1
        if p.pos <= n && (p.buf[p.pos] == UInt8('+') || p.buf[p.pos] == UInt8('-'))
            p.pos += 1
        end
        (p.pos <= n && UInt8('0') <= p.buf[p.pos] <= UInt8('9')) ||
            error("JSON 数字格式非法：指数部分缺少数字（位置 $(start)）")
        while p.pos <= n && (UInt8('0') <= p.buf[p.pos] <= UInt8('9'))
            p.pos += 1
        end
    end
    s = String(p.buf[start:p.pos-1])
    if is_float
        val = tryparse(Float64, s)
        val === nothing && error("JSON 浮点数解析失败：\"$(s)\"")
        return val
    end
    val = tryparse(Int64, s)
    if val !== nothing
        return val
    end
    fval = tryparse(Float64, s)
    fval === nothing && error("JSON 整数解析失败：\"$(s)\"")
    return fval
end

function _parse_literal!(p::_JsonParser, expected::String, val)
    m = ncodeunits(expected)
    p.pos + m - 1 <= length(p.buf) || error("JSON 字面量不完整，期望 $(expected)")
    for i in 1:m
        p.buf[p.pos + i - 1] == codeunit(expected, i) || error("JSON 非法字面量，期望 $(expected)")
    end
    p.pos += m
    return val
end

function _parse_value!(p::_JsonParser)
    _skip_ws!(p)
    n = length(p.buf)
    p.pos <= n || error("JSON 内容提前结束")
    b = p.buf[p.pos]
    if b == UInt8('"')
        return _parse_string!(p)
    elseif b == UInt8('{')
        p.depth >= _JSON_MAX_DEPTH && error("JSON 嵌套深度超过上限 ($(_JSON_MAX_DEPTH))")
        p.depth += 1
        p.pos += 1
        d = Dict{String,Any}()
        _skip_ws!(p)
        if p.pos <= n && p.buf[p.pos] == UInt8('}')
            p.pos += 1
            p.depth -= 1
            return d
        end
        while true
            _skip_ws!(p)
            p.pos <= n || error("JSON 对象未闭合")
            k = _parse_string!(p)
            _skip_ws!(p)
            (p.pos <= n && p.buf[p.pos] == UInt8(':')) || error("JSON 对象缺少冒号")
            p.pos += 1
            d[k] = _parse_value!(p)
            _skip_ws!(p)
            p.pos <= n || error("JSON 对象未闭合")
            if p.buf[p.pos] == UInt8(',')
                p.pos += 1
            elseif p.buf[p.pos] == UInt8('}')
                p.pos += 1
                p.depth -= 1
                return d
            else
                error("JSON 对象语法错误（位置 $(p.pos)）")
            end
        end
    elseif b == UInt8('[')
        p.depth >= _JSON_MAX_DEPTH && error("JSON 嵌套深度超过上限 ($(_JSON_MAX_DEPTH))")
        p.depth += 1
        p.pos += 1
        arr = Any[]
        _skip_ws!(p)
        if p.pos <= n && p.buf[p.pos] == UInt8(']')
            p.pos += 1
            p.depth -= 1
            return arr
        end
        while true
            push!(arr, _parse_value!(p))
            _skip_ws!(p)
            p.pos <= n || error("JSON 数组未闭合")
            if p.buf[p.pos] == UInt8(',')
                p.pos += 1
            elseif p.buf[p.pos] == UInt8(']')
                p.pos += 1
                p.depth -= 1
                return arr
            else
                error("JSON 数组语法错误（位置 $(p.pos)）")
            end
        end
    elseif b == UInt8('t')
        return _parse_literal!(p, "true", true)
    elseif b == UInt8('f')
        return _parse_literal!(p, "false", false)
    elseif b == UInt8('n')
        return _parse_literal!(p, "null", nothing)
    else
        return _parse_number!(p)
    end
end

function _json_parse(s::AbstractString)
    p = _JsonParser(Vector{UInt8}(codeunits(String(s))), 1, 0)
    val = _parse_value!(p)
    _skip_ws!(p)
    p.pos > length(p.buf) || error("JSON 末尾存在多余字符（位置 $(p.pos)）")
    return val
end
