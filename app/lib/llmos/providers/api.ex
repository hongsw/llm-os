defmodule LlmOs.Providers.Api do
  @moduledoc "Bounded speech and retrieval APIs; never opens a device."
  import Plug.Conn
  alias LlmOs.Providers

  def handle(conn, kind) do
    limit = if kind in ["stt", "tts"], do: 12_000_000, else: 1_048_576

    with {:ok, body, conn} <-
           read_body(conn, length: limit, read_length: limit, read_timeout: 5_000),
         {:ok, %{} = input} <- JSON.decode(body),
         :ok <- validate(kind, input),
         {:ok, config} <- Providers.config(input["model"], kind),
         :ok <- voice(kind, input, config),
         {:ok, response} <- Providers.Http.call(conn, config, payload(kind, input)),
         {:ok, output} <- output(kind, input, response),
         :ok <- dimension(kind, config, output) do
      conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(output))
    else
      {:more, _, conn} -> fail(conn, :input_too_large)
      {:error, reason} when is_atom(reason) -> fail(conn, reason)
      _ -> fail(conn, :invalid_request)
    end
  catch
    :exit, _ -> fail(conn, :provider_unavailable)
  end

  defp fail(conn, :cancelled), do: conn |> send_resp(204, "") |> halt()

  defp fail(conn, reason) do
    {status, code} =
      case reason do
        :input_too_large -> {413, "input_too_large"}
        :unsupported_audio -> {400, "unsupported_audio"}
        :invalid_request -> {400, "invalid_request"}
        :busy -> {429, "busy"}
        :provider_unavailable -> {503, "provider_unavailable"}
        :upstream_timeout -> {504, "upstream_timeout"}
        _ -> {502, "upstream_error"}
      end

    LlmOs.Router.error(conn, status, code, code, code)
  end

  defp str(x, max), do: is_binary(x) and String.valid?(x) and String.length(x) in 1..max
  defp texts(x), do: is_list(x) and length(x) in 1..32 and Enum.all?(x, &str(&1, 8192))
  defp fields(input, allowed), do: Enum.all?(Map.keys(input), &(&1 in allowed))

  def validate(kind, i) do
    good =
      str(i["model"], 128) and
        case kind do
          "embed" ->
            fields(i, ~w(model input)) and texts(i["input"])

          "rerank" ->
            fields(i, ~w(model query documents top_n)) and str(i["query"], 8192) and
              texts(i["documents"]) and
              (not Map.has_key?(i, "top_n") or
                 (is_integer(i["top_n"]) and i["top_n"] in 1..length(i["documents"])))

          "stt" ->
            fields(i, ~w(model audio language)) and i["language"] in ["ko", "en"] and
              str(i["audio"], 11_000_000)

          "tts" ->
            fields(i, ~w(model text language voice)) and i["language"] in ["ko", "en"] and
              str(i["text"], 1000) and str(i["voice"], 64)

          _ ->
            false
        end

    cond do
      not good ->
        {:error, :invalid_request}

      kind == "stt" ->
        with {:ok, audio} <- Base.decode64(i["audio"]),
             {:ok, _, seconds} <- wav(audio),
             true <- seconds <= 30 do
          :ok
        else
          _ -> {:error, :unsupported_audio}
        end

      true ->
        :ok
    end
  end

  defp dimension("embed", c, output) do
    if c["dimensions"] == length(hd(output.data).embedding),
      do: :ok,
      else: {:error, :upstream_error}
  end

  defp dimension(_, _, _), do: :ok

  defp voice("tts", i, c),
    do: if(i["voice"] in (c["voices"] || []), do: :ok, else: {:error, :invalid_request})

  defp voice(_, _, _), do: :ok
  defp payload("embed", i), do: %{"inputs" => i["input"]}
  defp payload("rerank", i), do: %{"query" => i["query"], "texts" => i["documents"]}
  defp payload("stt", i), do: %{"audio" => i["audio"], "lang" => i["language"]}

  defp payload("tts", i),
    do: %{"text" => i["text"], "lang" => i["language"], "voice" => i["voice"]}

  def output("embed", i, vectors) when is_list(vectors) do
    dim = if is_list(List.first(vectors)), do: length(hd(vectors)), else: 0

    if length(vectors) == length(i["input"]) and dim in 1..65_536 and
         Enum.all?(vectors, fn v ->
           is_list(v) and length(v) == dim and Enum.all?(v, &is_number/1)
         end) do
      {:ok,
       %{
         object: "list",
         model: i["model"],
         data:
           Enum.with_index(vectors, fn v, n -> %{object: "embedding", index: n, embedding: v} end)
       }}
    else
      {:error, :upstream_error}
    end
  end

  def output("rerank", i, rows) when is_list(rows) do
    n = length(i["documents"])

    valid =
      length(rows) == n and
        Enum.all?(rows, fn
          %{"index" => idx, "score" => score} ->
            is_integer(idx) and idx in 0..(n - 1) and is_number(score)

          _ ->
            false
        end)

    if valid and length(Enum.uniq_by(rows, & &1["index"])) == n do
      results =
        rows
        |> Enum.sort_by(&{-&1["score"], &1["index"]})
        |> Enum.take(i["top_n"] || n)
        |> Enum.map(&%{index: &1["index"], relevance_score: &1["score"]})

      {:ok, %{model: i["model"], results: results}}
    else
      {:error, :upstream_error}
    end
  end

  def output("stt", i, %{"text" => text}) when is_binary(text) and byte_size(text) <= 100_000,
    do: {:ok, %{text: text, model: i["model"], language: i["language"]}}

  def output("tts", i, %{"audio" => encoded}) when is_binary(encoded) do
    with {:ok, bytes} <- Base.decode64(encoded), {:ok, rate, _} <- wav(bytes) do
      {:ok, %{audio: encoded, format: "wav", sample_rate: rate, model: i["model"]}}
    else
      _ -> {:error, :upstream_error}
    end
  end

  def output(_, _, _), do: {:error, :upstream_error}
  # PCM WAV only: reject malformed headers, compressed formats and dishonest durations.
  def wav(<<"RIFF", size::little-32, "WAVE", chunks::binary>>) when size == byte_size(chunks) + 4,
    do: chunks(chunks, nil, nil)

  def wav(_), do: :error

  defp chunks(<<>>, {rate, align}, data)
       when is_integer(data) and data > 0 and rem(data, align) == 0,
       do: {:ok, rate, data / (rate * align)}

  defp chunks(<<id::binary-size(4), size::little-32, rest::binary>>, fmt, data)
       when byte_size(rest) >= size do
    padding = rem(size, 2)

    case rest do
      <<body::binary-size(size), _::binary-size(padding), tail::binary>> ->
        case {id, body, fmt, data} do
          {"fmt ",
           <<1::little-16, channels::little-16, rate::little-32, bytes::little-32,
             align::little-16, bits::little-16, _::binary>>, nil, _}
          when channels in 1..2 and rate in 8000..96000 and bits in [16, 24, 32] and
                 align == channels * div(bits, 8) and bytes == rate * align ->
            chunks(tail, {rate, align}, data)

          {"fmt ", _, _, _} ->
            :error

          {"data", _, _, nil} ->
            chunks(tail, fmt, size)

          {"data", _, _, _} ->
            :error

          _ ->
            chunks(tail, fmt, data)
        end

      _ ->
        :error
    end
  end

  defp chunks(_, _, _), do: :error
end
