defmodule LlmOs.Native do
  @moduledoc """
  The Rust NIF (`native/llmos_nif`), statically linked into `beam.smp`.

  There is no shared object: ERTS finds the NIF in its static table by this
  module's name, so the path given to `:erlang.load_nif/2` is only a label.
  Outside the image (plain `mix compile`, tests) the table has no entry and
  every function below raises `:nif_not_loaded`; `loaded?/0` says which.
  """
  @on_load :init

  @doc false
  def init do
    result = :erlang.load_nif(~c"llmos_nif", 0)
    :persistent_term.put({__MODULE__, :load}, result)
    # Never fail the module load: the build host compiles and loads this
    # module with an ordinary beam.smp that has no such static NIF.
    :ok
  end

  @doc "`:ok` if the static NIF was found, else the `load_nif` error."
  def load_result, do: :persistent_term.get({__MODULE__, :load}, {:error, :not_attempted})
  def loaded?, do: load_result() == :ok

  def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
  def echo(_binary), do: :erlang.nif_error(:nif_not_loaded)
  def info, do: :erlang.nif_error(:nif_not_loaded)

  @doc "Reads a GGUF and its tokenizer.json. Dirty I/O scheduler. `{:ok, {model, meta}} | {:error, msg}`."
  def load_model(_gguf_path, _tokenizer_path), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Starts a generation on a native thread and returns at once
  (`{:ok, :ok} | {:error, :busy}`). `pid` then receives
  `{:llmos_token, job, text}`..., and finally
  `{:llmos_done, job, :stop | :length | :cancelled, stats}` or
  `{:llmos_error, job, message}`.
  """
  def generate(_model, _pid, _job, _prompt, _max_tokens, _temperature, _top_p, _top_k, _seed, _repeat_penalty),
    do: :erlang.nif_error(:nif_not_loaded)

  def cancel(_model), do: :erlang.nif_error(:nif_not_loaded)
  def count_tokens(_model, _text), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  llama.cpp backend: loads a GGUF (its tokenizer is inside the file).
  `load_mode`: 0 read into memory, 1 mmap, 4 direct I/O, plus 0x100 for no
  weight repacking; `n_threads` 0 = one
  per CPU. Dirty I/O scheduler. `{:ok, {model, meta}} | {:error, msg}`.
  """
  def llama_load(_gguf_path, _n_ctx, _n_threads, _load_mode), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Same contract and messages as `generate/10`, for a `llama_load/4` model.
  `reuse_gap` (N >= 0): the prompt is the cached one with whole messages cut
  out (llmos-pressure `sliding_window`); the cut run is dropped from the KV
  cache and the kept tokens after it are shifted back instead of evaluated
  again (stats `shifted_tokens`), at most N such turns in a row, then one is
  evaluated in full. 0: off.
  """
  def llama_generate(_model, _pid, _job, _prompt, _max_tokens, _temperature, _top_p, _top_k, _seed, _repeat_penalty, _reuse_gap),
    do: :erlang.nif_error(:nif_not_loaded)

  def llama_cancel(_model), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Terminal mode of `path` (`""` = stdin): `canonical` line input or bytes as
  typed, and the kernel's `echo`. `{:ok, :ok} | {:error, msg}`.
  """
  def tty_mode(_path, _canonical, _echo), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Opens a terminal without making it the controlling one. `{:ok, fd} | {:error, msg}`."
  def tty_open(_path), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Blocking read of up to `max` bytes (dirty I/O). `{:ok, binary} | {:error, msg}`."
  def tty_read(_fd, _max), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Writes to a terminal, opened for this one write (dirty I/O). `{:ok, :ok} | {:error, msg}`."
  def tty_write(_path, _data), do: :erlang.nif_error(:nif_not_loaded)

  @doc "`tty_mode/3` as `:ok | {:error, reason}`, also without the NIF."
  def tty_mode_safe(path, canonical, echo) do
    case if(loaded?(), do: tty_mode(path, canonical, echo), else: {:error, "nif not loaded"}) do
      {:ok, _} -> :ok
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "`tty_open/1`, also without the NIF."
  def tty_open_safe(path),
    do: if(loaded?(), do: tty_open(path), else: {:error, "nif not loaded"})

  @doc """
  `tty_write/2` as `:ok | {:error, reason}`, also without the NIF. Never
  raises: a stack trace could show the data.
  """
  def tty_write_safe(path, data) do
    case if(loaded?(), do: tty_write(path, data), else: {:error, "nif not loaded"}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:error, "tty_write failed"}
  end

  def llama_count_tokens(_model, _text), do: :erlang.nif_error(:nif_not_loaded)
end
