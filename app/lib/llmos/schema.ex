defmodule LlmOs.Schema do
  @moduledoc """
  A small JSON Schema checker for the machine's own contracts
  (`priv/schemas/*.json`): the app manifest, the built-in tool table and
  task instructions.

  Only the keywords below are understood. `check!/1` refuses a schema that
  uses any other one, so a schema file cannot silently ask for something
  this checker ignores. The subset follows JSON Schema 2020-12:

    * `type` (a name or a list: object, array, string, number, integer,
      boolean, null; an integer is also a float with no fraction)
    * `properties`, `required`, `additionalProperties` (boolean or schema),
      `minProperties`
    * `items`
    * `enum`, `const`
    * `pattern`, written as JSON Schema wants it (ECMA-262 style, anchored
      by the schema itself with `^...$`). Compiled with `dollar_endonly`,
      so `$` is the end of the string as in ECMA-262: PCRE's default would
      also let `$` match before a final newline, and `"hello\\n"` would pass
      `^[a-z]+$`. Only the syntax both understand is meant to be used
      (classes, ranges, quantifiers, `^`, `$`).
    * `minLength`, `maxLength`
    * `minimum`, `maximum`, `exclusiveMinimum`
    * `minItems`, `uniqueItems`, `contains`
    * `allOf`, `oneOf`, `not`, `if` / `then` / `else`
    * `format`: only `"regex"` (the string must compile as a pattern)
    * `$ref` to `#/$defs/<name>`, and `$defs`
    * annotations that change nothing: `$schema`, `$id`, `$comment`,
      `title`, `description`, `examples`, `default`

  One keyword of our own, `x-message`: the text after the path when the
  value fails this schema's own `const`, `enum` or `pattern` (with `%v` for
  the value). Other checkers ignore `x-` keywords.

  No dependency: the image takes pure-BEAM code only, and this is about 250
  lines (docs/research/spec-languages.ko.md 5절 A).
  """

  @known ~w($schema $id $comment $defs $ref title description examples default
            type properties required additionalProperties minProperties items
            enum const pattern minLength maxLength minimum maximum exclusiveMinimum
            minItems uniqueItems contains format
            allOf oneOf not if then else x-message)

  @types ~w(object array string number integer boolean null)

  @doc "Reads and decodes a schema file and checks it. For module attributes."
  def load!(path) do
    schema = path |> File.read!() |> JSON.decode!()
    check!(schema)
    schema
  end

  @doc """
  Raises if `schema` uses a keyword this checker does not implement, a type
  it does not know, or a `$ref` that points nowhere.
  """
  def check!(schema), do: check!(schema, schema, "#")

  defp check!(%{} = s, root, at) do
    case Map.keys(s) -- @known do
      [] -> :ok
      extra -> raise ArgumentError, "#{at}: unsupported schema keywords #{inspect(extra)}"
    end

    for t <- List.wrap(s["type"]),
        t not in @types,
        do: raise(ArgumentError, "#{at}: unknown type #{inspect(t)}")

    if ref = s["$ref"], do: resolve!(root, ref)
    if p = s["pattern"], do: pattern!(p)

    for {k, sub} <- s["properties"] || %{}, do: check!(sub, root, "#{at}/properties/#{k}")
    for {k, sub} <- s["$defs"] || %{}, do: check!(sub, root, "#{at}/$defs/#{k}")

    for k <- ~w(items additionalProperties if then else not contains),
        is_map(s[k]),
        do: check!(s[k], root, "#{at}/#{k}")

    for k <- ~w(allOf oneOf), {sub, i} <- Enum.with_index(s[k] || []),
        do: check!(sub, root, "#{at}/#{k}/#{i}")

    if Map.has_key?(s, "format") and s["format"] != "regex",
      do: raise(ArgumentError, "#{at}: only format \"regex\" is understood")

    :ok
  end

  defp check!(b, _root, _at) when is_boolean(b), do: :ok

  defp check!(other, _root, at),
    do: raise(ArgumentError, "#{at}: not a schema: #{inspect(other)}")

  defp resolve!(root, "#/$defs/" <> name) do
    root["$defs"][name] || raise ArgumentError, "$ref #/$defs/#{name} points nowhere"
  end

  defp resolve!(_root, ref), do: raise(ArgumentError, "only #/$defs/... refs, got #{ref}")

  @doc """
  `:ok` or `{:error, messages}`. Each message starts with the path of the
  value (`otp.app`, `exec.args[1]`; the whole value has no path), so it can
  be shown as is. `root` resolves `$ref`s; it is `schema` unless `schema`
  was taken out of a bigger document.
  """
  def validate(schema, value, root \\ nil) do
    case errors(schema, value, root || schema, "") do
      [] -> :ok
      errs -> {:error, errs}
    end
  end

  @doc "Like `validate/3` but one string, the messages joined by `; `."
  def validate_text(schema, value, root \\ nil) do
    with {:error, errs} <- validate(schema, value, root), do: {:error, Enum.join(errs, "; ")}
  end

  defp errors(true, _v, _root, _path), do: []
  defp errors(false, _v, _root, path), do: [msg(path, "is not allowed")]

  defp errors(%{"$ref" => "#/$defs/" <> name} = s, v, root, path) do
    errors(root["$defs"][name], v, root, path) ++ errors(Map.delete(s, "$ref"), v, root, path)
  end

  defp errors(%{} = s, v, root, path) do
    # A wrong type makes the other keywords meaningless: report only that.
    case type_error(s, v, path) do
      nil ->
        Enum.concat([
          value_errors(s, v, path),
          object_errors(s, v, root, path),
          array_errors(s, v, root, path),
          Enum.flat_map(s["allOf"] || [], &errors(&1, v, root, path)),
          one_of(s, v, root, path),
          negation(s, v, root, path),
          conditional(s, v, root, path)
        ])

      err ->
        [err]
    end
  end

  defp type_error(%{"type" => t}, v, path) do
    ts = List.wrap(t)
    if Enum.any?(ts, &is_type?(&1, v)), do: nil, else: msg(path, "must be #{type_words(ts)}")
  end

  defp type_error(_, _, _), do: nil

  defp is_type?("object", v), do: is_map(v)
  defp is_type?("array", v), do: is_list(v)
  defp is_type?("string", v), do: is_binary(v)
  defp is_type?("number", v), do: is_number(v)
  defp is_type?("integer", v), do: is_integer(v) or (is_float(v) and v == trunc(v))
  defp is_type?("boolean", v), do: is_boolean(v)
  defp is_type?("null", v), do: is_nil(v)

  defp type_words(ts) do
    ts
    |> Enum.map(fn
      "object" -> "an object"
      "array" -> "an array"
      "string" -> "a string"
      "number" -> "a number"
      "integer" -> "a whole number"
      "boolean" -> "true or false"
      "null" -> "null"
    end)
    |> Enum.join(" or ")
  end

  defp value_errors(s, v, path) do
    custom = fn default ->
      case s["x-message"] do
        nil -> msg(path, default)
        m -> msg(path, String.replace(m, "%v", show(v)))
      end
    end

    [
      (Map.has_key?(s, "const") and v != s["const"]) &&
        custom.("must be #{show(s["const"])}, got #{show(v)}"),
      (Map.has_key?(s, "enum") and v not in s["enum"]) &&
        custom.("must be one of #{Enum.map_join(s["enum"], ", ", &plain/1)}, got #{show(v)}"),
      (is_binary(v) and is_binary(s["pattern"]) and
         not Regex.match?(pattern!(s["pattern"]), v)) &&
        custom.("must match #{s["pattern"]}"),
      (is_binary(v) and is_integer(s["minLength"]) and String.length(v) < s["minLength"]) &&
        msg(path, "must be at least #{s["minLength"]} characters"),
      (is_binary(v) and is_integer(s["maxLength"]) and String.length(v) > s["maxLength"]) &&
        msg(path, "must be at most #{s["maxLength"]} characters"),
      (is_number(v) and is_number(s["minimum"]) and v < s["minimum"]) &&
        msg(path, "must be at least #{s["minimum"]}"),
      (is_number(v) and is_number(s["maximum"]) and v > s["maximum"]) &&
        msg(path, "must be at most #{s["maximum"]}"),
      (is_number(v) and is_number(s["exclusiveMinimum"]) and v <= s["exclusiveMinimum"]) &&
        msg(path, "must be more than #{s["exclusiveMinimum"]}"),
      (is_binary(v) and s["format"] == "regex" and not regex?(v)) &&
        msg(path, "must be a regular expression")
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp object_errors(s, %{} = v, root, path) do
    props = s["properties"] || %{}

    missing =
      for k <- s["required"] || [], not Map.has_key?(v, k), do: msg(join(path, k), "is missing")

    few =
      if is_integer(s["minProperties"]) and map_size(v) < s["minProperties"],
        do: [
          msg(path, "needs at least #{s["minProperties"]} of #{Enum.join(Map.keys(props), ", ")}")
        ],
        else: []

    declared =
      for {k, sub} <- Enum.sort(props),
          Map.has_key?(v, k),
          e <- errors(sub, v[k], root, join(path, k)),
          do: e

    extra =
      case s["additionalProperties"] do
        nil ->
          []

        add ->
          others = v |> Map.keys() |> Enum.reject(&Map.has_key?(props, &1)) |> Enum.sort()

          if add == false and others != [] do
            [
              msg(
                path,
                "has unknown #{plural(others)} #{Enum.join(others, ", ")} (only #{Enum.join(Enum.sort(Map.keys(props)), ", ")})"
              )
            ]
          else
            for k <- others, e <- errors(add, v[k], root, join(path, k)), do: e
          end
      end

    missing ++ few ++ declared ++ extra
  end

  defp object_errors(_, _, _, _), do: []

  defp array_errors(s, v, root, path) when is_list(v) do
    items =
      case s["items"] do
        nil -> []
        sub -> for {x, i} <- Enum.with_index(v), e <- errors(sub, x, root, "#{path}[#{i}]"), do: e
      end

    [
      items,
      if(is_integer(s["minItems"]) and length(v) < s["minItems"],
        do: [msg(path, "needs at least #{s["minItems"]} items")],
        else: []
      ),
      if(s["uniqueItems"] == true and length(Enum.uniq(v)) != length(v),
        do: [msg(path, "must not repeat items")],
        else: []
      ),
      if(Map.has_key?(s, "contains") and not Enum.any?(v, &(errors(s["contains"], &1, root, path) == [])),
        do: [msg(path, "must contain an item that is #{describe(s["contains"])}")],
        else: []
      )
    ]
    |> Enum.concat()
  end

  defp array_errors(_, _, _, _), do: []

  # Exactly one alternative. When none fits, the errors of the closest one
  # (fewest errors) say why; with a `check`-style discriminator that is the
  # alternative the value meant.
  defp one_of(%{"oneOf" => alts}, v, root, path) do
    errs = Enum.map(alts, &errors(&1, v, root, path))

    case Enum.count(errs, &(&1 == [])) do
      1 -> []
      0 -> Enum.min_by(errs, &length/1)
      n -> [msg(path, "matches #{n} alternatives where exactly one is allowed")]
    end
  end

  defp one_of(_, _, _, _), do: []

  defp negation(%{"not" => sub}, v, root, path) do
    if errors(sub, v, root, path) == [], do: [msg(path, "is not allowed here")], else: []
  end

  defp negation(_, _, _, _), do: []

  defp describe(%{"const" => c}), do: show(c)
  defp describe(_), do: "as required"

  defp regex?(v), do: match?({:ok, _}, Regex.compile(v, [:unicode]))

  defp conditional(%{"if" => c} = s, v, root, path) do
    if errors(c, v, root, path) == [],
      do: errors(Map.get(s, "then", true), v, root, path),
      else: errors(Map.get(s, "else", true), v, root, path)
  end

  defp conditional(_, _, _, _), do: []

  # Unicode, and `$` only at the very end (see the moduledoc).
  defp pattern!(p), do: Regex.compile!(p, [:unicode, :dollar_endonly])

  defp join("", k), do: k
  defp join(path, k), do: path <> "." <> k

  defp msg("", text), do: "the value " <> text
  defp msg(path, text), do: path <> " " <> text

  defp plural([_]), do: "field"
  defp plural(_), do: "fields"

  defp plain(s) when is_binary(s), do: s
  defp plain(v), do: show(v)

  defp show(v), do: JSON.encode!(v)
end
