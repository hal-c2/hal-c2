defmodule HalC2.Templates.Package do
  @moduledoc """
  Reading and validating an app template package directory (`<root>/<id>/template.json`).

  Mirrors `HalC2.Plugins.Package`: strict slug ids, safe relative package paths,
  content revision hashing, and graceful reporting of broken or newer-schema
  manifests without taking down the catalog.
  """

  @schema_version 1
  @slug ~r/\A[a-z][a-z0-9-]*\z/
  @rel_path ~r/\A(?!\/)(?!.*(?:^|\/)\.\.(?:\/|$))[\w.\/-]+\z/
  @categories ~w(starter desktop web plugin business communications other)
  @max_slug 64
  @max_path 240
  @max_file_bytes 5 * 1024 * 1024

  @type manifest :: %{
          schema_version: pos_integer(),
          id: String.t(),
          name: String.t(),
          version: String.t(),
          description: String.t(),
          category: String.t(),
          tags: [String.t()],
          author: String.t() | map() | nil,
          homepage: String.t() | nil,
          license: String.t() | nil,
          icon: String.t() | nil,
          screenshots: [map()],
          stack: map(),
          mise: map() | nil,
          instructions: map() | nil,
          options: [map()],
          files_dir: String.t() | nil
        }

  def schema_version, do: @schema_version

  @doc """
  Reads a template package directory and validates `template.json`.

  Returns:
    * `{:ok, manifest, revision}`
    * `{:incompatible, partial, message, revision}` when `schemaVersion` is newer
    * `{:error, partial, message, revision}` on invalid/missing manifest
  """
  # sobelow_skip ["Traversal.FileModule"]
  def read(dir) when is_binary(dir) do
    id = Path.basename(dir)
    manifest_path = Path.join(dir, "template.json")
    rev = revision(dir)

    cond do
      not valid_slug?(id) ->
        {:error, %{id: id, name: id},
         "Template directory name #{inspect(id)} is not a valid slug.", rev}

      not File.regular?(manifest_path) ->
        {:error, %{id: id, name: id}, "Missing template.json.", rev}

      true ->
        with {:ok, raw} <- read_manifest_json(manifest_path),
             :ok <- check_schema_version(raw, id) do
          case validate_manifest(raw, dir, id) do
            {:ok, manifest} -> {:ok, manifest, rev}
            {:error, msg} -> {:error, partial_info(raw, id), msg, rev}
          end
        else
          {:incompatible, msg, raw} ->
            {:incompatible, partial_info(raw, id), msg, rev}

          {:error, msg} ->
            {:error, %{id: id, name: id}, msg, rev}
        end
    end
  end

  @doc "True when `candidate` is a valid semver strictly greater than `baseline`."
  def newer_version?(candidate, baseline)
      when is_binary(candidate) and is_binary(baseline) do
    case {parse_version(candidate), parse_version(baseline)} do
      {{:ok, a}, {:ok, b}} -> Version.compare(a, b) == :gt
      _ -> false
    end
  end

  def newer_version?(_, _), do: false

  defp parse_version(v) do
    case Version.parse(v) do
      {:ok, parsed} -> {:ok, parsed}
      :error -> Version.parse(v <> ".0")
    end
  end

  @doc "Reads a single relative asset/file inside a template package directory."
  # sobelow_skip ["Traversal.FileModule"]
  def read_file(dir, rel_path) when is_binary(dir) and is_binary(rel_path) do
    with :ok <- check_rel_path(rel_path, "path"),
         {:ok, resolved} <- resolve_inside(dir, rel_path),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(resolved),
         true <- size <= @max_file_bytes || {:error, "Template file exceeds size limit."},
         {:ok, content} <- File.read(resolved) do
      {:ok,
       %{
         "contentBase64" => Base.encode64(content),
         "contentType" => content_type(rel_path)
       }}
    else
      {:ok, %File.Stat{type: type}} ->
        {:error, "Template file is not a regular file (#{type}): #{rel_path}"}

      {:error, msg} when is_binary(msg) ->
        {:error, msg}

      {:error, _} ->
        {:error, "Template file not found: #{rel_path}"}

      false ->
        {:error, "Template file exceeds size limit."}
    end
  end

  @doc "Converts a parsed manifest into the JSON wire entry returned by `templates.list`."
  def to_entry(%{} = manifest, meta) do
    %{
      "id" => manifest.id,
      "name" => manifest.name,
      "version" => manifest.version,
      "description" => manifest.description,
      "category" => manifest.category,
      "tags" => manifest.tags,
      "author" => manifest.author,
      "homepage" => manifest.homepage,
      "license" => manifest.license,
      "icon" => manifest.icon,
      "screenshots" => manifest.screenshots,
      "stack" => manifest.stack,
      "mise" => manifest.mise,
      "instructions" => manifest.instructions,
      "options" => manifest.options,
      "source" => meta.source,
      "bundled" => meta.bundled,
      "status" => "ready",
      "error" => nil,
      "revision" => meta.revision,
      "passedOver" => Map.get(meta, :passed_over),
      "replacesBundled" => Map.get(meta, :replaces_bundled)
    }
  end

  def to_error_entry(partial, status, message, meta) do
    id = partial[:id] || meta[:id] || "unknown"

    %{
      "id" => id,
      "name" => partial[:name] || id,
      "version" => partial[:version],
      "description" => partial[:description] || "",
      "category" => partial[:category] || "other",
      "tags" => [],
      "author" => nil,
      "homepage" => nil,
      "license" => nil,
      "icon" => nil,
      "screenshots" => [],
      "stack" => nil,
      "mise" => nil,
      "instructions" => nil,
      "options" => [],
      "source" => meta.source,
      "bundled" => meta.bundled,
      "status" => status,
      "error" => message,
      "revision" => meta.revision,
      "passedOver" => Map.get(meta, :passed_over),
      "replacesBundled" => Map.get(meta, :replaces_bundled)
    }
  end

  def valid_slug?(s) when is_binary(s),
    do: byte_size(s) > 0 and byte_size(s) <= @max_slug and Regex.match?(@slug, s)

  def valid_slug?(_), do: false

  def valid_rel_path?(p) when is_binary(p),
    do: byte_size(p) > 0 and byte_size(p) <= @max_path and Regex.match?(@rel_path, p)

  def valid_rel_path?(_), do: false

  # sobelow_skip ["Traversal.FileModule"]
  defp read_manifest_json(path) do
    case File.read(path) do
      {:ok, bytes} ->
        case JSON.decode(bytes) do
          {:ok, %{} = map} -> {:ok, map}
          {:ok, _} -> {:error, "template.json must contain a JSON object."}
          {:error, _} -> {:error, "template.json is not valid JSON."}
        end

      {:error, reason} ->
        {:error, "Could not read template.json: #{inspect(reason)}"}
    end
  end

  defp check_schema_version(%{"schemaVersion" => @schema_version}, _id), do: :ok

  defp check_schema_version(%{"schemaVersion" => v} = raw, _id)
       when is_integer(v) and v > @schema_version do
    {:incompatible,
     "Requires template schemaVersion #{v}, but this HAL-C2 supports schemaVersion #{@schema_version}.",
     raw}
  end

  defp check_schema_version(raw, _id) do
    {:error,
     "template.json must declare schemaVersion: #{@schema_version} (got #{inspect(raw["schemaVersion"])})."}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp validate_manifest(raw, dir, expected_id) do
    with {:ok, id} <- req_slug(raw, "id"),
         :ok <-
           if(id == expected_id,
             do: :ok,
             else:
               {:error,
                "Manifest id #{inspect(id)} must match directory name #{inspect(expected_id)}."}
           ),
         {:ok, name} <- req_non_empty(raw, "name"),
         {:ok, version} <- req_non_empty(raw, "version"),
         {:ok, description} <- req_non_empty(raw, "description"),
         {:ok, category} <- opt_category(raw["category"]),
         {:ok, tags} <- opt_string_list(raw["tags"], "tags"),
         {:ok, author} <- opt_author(raw["author"]),
         {:ok, homepage} <- opt_non_empty(raw["homepage"], "homepage"),
         {:ok, license} <- opt_non_empty(raw["license"], "license"),
         {:ok, icon} <- opt_rel_path(raw["icon"], "icon"),
         {:ok, screenshots} <- opt_screenshots(raw["screenshots"]),
         {:ok, stack} <- req_stack(raw["stack"]),
         {:ok, mise} <- opt_mise(raw["mise"]),
         {:ok, instructions} <- opt_instructions(raw["instructions"]),
         {:ok, options} <- opt_options(raw["options"]),
         {:ok, files_dir} <- opt_files_dir(raw["filesDir"], dir) do
      {:ok,
       %{
         schema_version: @schema_version,
         id: id,
         name: name,
         version: version,
         description: description,
         category: category,
         tags: tags,
         author: author,
         homepage: homepage,
         license: license,
         icon: icon,
         screenshots: screenshots,
         stack: stack,
         mise: mise,
         instructions: instructions,
         options: options,
         files_dir: files_dir
       }}
    end
  end

  defp partial_info(%{} = raw, fallback_id) do
    %{
      id: fallback_id,
      name: if(is_binary(raw["name"]) and raw["name"] != "", do: raw["name"], else: fallback_id),
      version: if(is_binary(raw["version"]), do: raw["version"], else: nil),
      description: if(is_binary(raw["description"]), do: raw["description"], else: ""),
      category: if(raw["category"] in @categories, do: raw["category"], else: "other")
    }
  end

  defp req_slug(map, key) do
    case map[key] do
      s when is_binary(s) ->
        if valid_slug?(s), do: {:ok, s}, else: {:error, "#{key} must be a lowercase slug."}

      _ ->
        {:error, "#{key} is required and must be a lowercase slug."}
    end
  end

  defp req_non_empty(map, key) do
    case map[key] do
      s when is_binary(s) ->
        trimmed = String.trim(s)
        if trimmed != "", do: {:ok, trimmed}, else: {:error, "#{key} must be non-empty."}

      _ ->
        {:error, "#{key} is required."}
    end
  end

  defp opt_non_empty(nil, _key), do: {:ok, nil}

  defp opt_non_empty(s, key) when is_binary(s) do
    trimmed = String.trim(s)
    if trimmed != "", do: {:ok, trimmed}, else: {:error, "#{key} must be non-empty when set."}
  end

  defp opt_non_empty(_, key), do: {:error, "#{key} must be a string."}

  defp opt_category(nil), do: {:ok, "other"}
  defp opt_category(c) when c in @categories, do: {:ok, c}
  defp opt_category(c), do: {:error, "Unsupported category #{inspect(c)}."}

  defp opt_string_list(nil, _key), do: {:ok, []}

  defp opt_string_list(list, key) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and String.trim(&1) != "")) do
      {:ok, list}
    else
      {:error, "#{key} must be a list of non-empty strings."}
    end
  end

  defp opt_string_list(_, key), do: {:error, "#{key} must be a list of strings."}

  defp opt_author(nil), do: {:ok, nil}

  defp opt_author(s) when is_binary(s) do
    if String.trim(s) != "",
      do: {:ok, String.trim(s)},
      else: {:error, "author must be non-empty."}
  end

  defp opt_author(%{"name" => name} = map) when is_binary(name) do
    with true <- String.trim(name) != "" || {:error, "author.name must be non-empty."},
         {:ok, url} <- opt_non_empty(map["url"], "author.url") do
      {:ok,
       if(url,
         do: %{"name" => String.trim(name), "url" => url},
         else: %{"name" => String.trim(name)}
       )}
    end
  end

  defp opt_author(_), do: {:error, "author must be a string or {name, url?}."}

  defp check_rel_path(path, key) do
    if valid_rel_path?(path),
      do: :ok,
      else: {:error, "#{key} must be a safe relative package path."}
  end

  defp opt_rel_path(nil, _key), do: {:ok, nil}

  defp opt_rel_path(path, key) when is_binary(path) do
    with :ok <- check_rel_path(path, key), do: {:ok, path}
  end

  defp opt_rel_path(_, key), do: {:error, "#{key} must be a relative path string."}

  defp opt_screenshots(nil), do: {:ok, []}

  defp opt_screenshots(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      %{"path" => p} = item, {:ok, acc} when is_binary(p) ->
        with :ok <- check_rel_path(p, "screenshots[].path"),
             true <- is_nil(item["caption"]) or is_binary(item["caption"]) do
          entry =
            if is_binary(item["caption"]),
              do: %{"path" => p, "caption" => item["caption"]},
              else: %{"path" => p}

          {:cont, {:ok, [entry | acc]}}
        else
          {:error, msg} -> {:halt, {:error, msg}}
          false -> {:halt, {:error, "screenshots[].caption must be a string."}}
        end

      _, _ ->
        {:halt, {:error, "screenshots must be a list of {path, caption?} objects."}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp opt_screenshots(_), do: {:error, "screenshots must be a list."}

  defp req_stack(%{} = stack) do
    with {:ok, summary} <- req_non_empty(stack, "summary"),
         {:ok, runtime} <- opt_non_empty(stack["runtime"], "stack.runtime"),
         {:ok, framework} <- opt_non_empty(stack["framework"], "stack.framework"),
         {:ok, ui} <- opt_non_empty(stack["ui"], "stack.ui"),
         {:ok, libraries} <- opt_string_list(stack["libraries"], "stack.libraries") do
      base = %{"summary" => summary}

      result =
        base
        |> put_if("runtime", runtime)
        |> put_if("framework", framework)
        |> put_if("ui", ui)
        |> put_if("libraries", if(libraries == [], do: nil, else: libraries))

      {:ok, result}
    end
  end

  defp req_stack(_), do: {:error, "stack is required and must include a summary."}

  defp opt_mise(nil), do: {:ok, nil}

  defp opt_mise(%{} = mise) do
    with {:ok, tools} <- opt_string_map(mise["tools"], "mise.tools"),
         {:ok, tasks} <- opt_string_map(mise["tasks"], "mise.tasks"),
         {:ok, skills} <- opt_string_map(mise["skills"], "mise.skills"),
         {:ok, setup} <- opt_string_list(mise["setupCommands"], "mise.setupCommands") do
      result =
        %{}
        |> put_if("tools", tools)
        |> put_if("tasks", tasks)
        |> put_if("skills", skills)
        |> put_if("setupCommands", if(setup == [], do: nil, else: setup))

      {:ok, result}
    end
  end

  defp opt_mise(_), do: {:error, "mise must be an object."}

  defp opt_string_map(nil, _key), do: {:ok, nil}

  defp opt_string_map(%{} = map, key) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and k != "" and is_binary(v) and v != "" end) do
      {:ok, map}
    else
      {:error, "#{key} must map non-empty strings to non-empty strings."}
    end
  end

  defp opt_string_map(_, key), do: {:error, "#{key} must be an object of strings."}

  defp opt_instructions(nil), do: {:ok, nil}

  defp opt_instructions(%{} = ins) do
    with true <-
           (is_nil(ins["system"]) or is_binary(ins["system"])) ||
             {:error, "instructions.system must be a string."},
         true <-
           (is_nil(ins["agentsMd"]) or is_binary(ins["agentsMd"])) ||
             {:error, "instructions.agentsMd must be a string."},
         true <-
           (is_nil(ins["promptPlaceholder"]) or is_binary(ins["promptPlaceholder"])) ||
             {:error, "instructions.promptPlaceholder must be a string."},
         true <-
           (is_nil(ins["promptHint"]) or is_binary(ins["promptHint"])) ||
             {:error, "instructions.promptHint must be a string."},
         {:ok, examples} <- opt_string_list(ins["examplePrompts"], "instructions.examplePrompts") do
      result =
        %{}
        |> put_if("system", ins["system"])
        |> put_if("agentsMd", ins["agentsMd"])
        |> put_if("promptPlaceholder", ins["promptPlaceholder"])
        |> put_if("promptHint", ins["promptHint"])
        |> put_if("examplePrompts", if(examples == [], do: nil, else: examples))

      {:ok, result}
    end
  end

  defp opt_instructions(_), do: {:error, "instructions must be an object."}

  defp opt_options(nil), do: {:ok, []}

  defp opt_options(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn item, {:ok, acc, seen} ->
      case validate_option(item) do
        {:ok, opt} ->
          key = opt["key"]

          if MapSet.member?(seen, key) do
            {:halt, {:error, "Duplicate template option key #{inspect(key)}."}}
          else
            {:cont, {:ok, [opt | acc], MapSet.put(seen, key)}}
          end

        {:error, msg} ->
          {:halt, {:error, msg}}
      end
    end)
    |> case do
      {:ok, acc, _} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp opt_options(_), do: {:error, "options must be a list."}

  defp validate_option(%{"key" => key, "label" => label, "type" => type} = raw) do
    with true <- valid_slug?(key) || {:error, "Option key #{inspect(key)} must be a valid slug."},
         true <-
           (is_binary(label) and String.trim(label) != "") ||
             {:error, "Option label must be non-empty."},
         true <-
           (is_nil(raw["description"]) or is_binary(raw["description"])) ||
             {:error, "Option description must be a string."} do
      base =
        %{"key" => key, "label" => String.trim(label), "type" => type}
        |> put_if("description", raw["description"])

      case type do
        "boolean" ->
          with true <-
                 (is_nil(raw["default"]) or is_boolean(raw["default"])) ||
                   {:error, "Boolean option #{key} default must be true or false."},
               {:ok, instructions} <-
                 opt_optional_string(raw["instructions"], "option #{key}.instructions"),
               {:ok, when_false} <-
                 opt_optional_string(
                   raw["instructionsWhenFalse"],
                   "option #{key}.instructionsWhenFalse"
                 ),
               {:ok, mise_tools} <- opt_string_map(raw["miseTools"], "option #{key}.miseTools"),
               {:ok, skills} <- opt_string_map(raw["skills"], "option #{key}.skills") do
            {:ok,
             base
             |> put_if("default", raw["default"])
             |> put_if("instructions", instructions)
             |> put_if("instructionsWhenFalse", when_false)
             |> put_if("miseTools", mise_tools)
             |> put_if("skills", skills)}
          end

        "text" ->
          with true <-
                 ((is_nil(raw["default"]) or is_binary(raw["default"])) and
                    (is_nil(raw["placeholder"]) or is_binary(raw["placeholder"]))) ||
                   {:error, "Text option #{key} default/placeholder must be strings."},
               {:ok, instructions} <-
                 opt_optional_string(raw["instructions"], "option #{key}.instructions") do
            {:ok,
             base
             |> put_if("default", raw["default"])
             |> put_if("placeholder", raw["placeholder"])
             |> put_if("instructions", instructions)}
          end

        "choice" ->
          validate_choice_option(base, raw)

        other ->
          {:error, "Unsupported option type #{inspect(other)}."}
      end
    end
  end

  defp validate_option(_), do: {:error, "Each option must specify key, label, and type."}

  defp opt_optional_string(nil, _key), do: {:ok, nil}
  defp opt_optional_string(s, _key) when is_binary(s), do: {:ok, s}
  defp opt_optional_string(_, key), do: {:error, "#{key} must be a string."}

  defp validate_choice_option(base, %{"choices" => choices} = raw)
       when is_list(choices) and choices != [] do
    key = base["key"]

    validated =
      Enum.reduce_while(choices, {:ok, []}, fn item, {:ok, acc} ->
        case validate_choice_item(item, key) do
          {:ok, choice} -> {:cont, {:ok, [choice | acc]}}
          {:error, msg} -> {:halt, {:error, msg}}
        end
      end)

    with {:ok, rev_choices} <- validated do
      clean_choices = Enum.reverse(rev_choices)

      if not is_nil(raw["default"]) and
           not Enum.any?(clean_choices, &(&1["value"] == raw["default"])) do
        {:error, "Choice option #{key} default must match one of its choices."}
      else
        {:ok,
         base
         |> Map.put("choices", clean_choices)
         |> put_if("default", raw["default"])}
      end
    end
  end

  defp validate_choice_option(base, _),
    do: {:error, "Choice option #{base["key"]} must define a non-empty choices list."}

  defp validate_choice_item(%{"value" => v, "label" => l} = item, key)
       when is_binary(v) and v != "" and is_binary(l) and l != "" do
    with {:ok, desc} <-
           opt_optional_string(item["description"], "option #{key} choice description"),
         {:ok, ins} <-
           opt_optional_string(item["instructions"], "option #{key} choice instructions"),
         {:ok, tools} <- opt_string_map(item["miseTools"], "option #{key} choice miseTools"),
         {:ok, skills} <- opt_string_map(item["skills"], "option #{key} choice skills") do
      {:ok,
       %{"value" => v, "label" => l}
       |> put_if("description", desc)
       |> put_if("instructions", ins)
       |> put_if("miseTools", tools)
       |> put_if("skills", skills)}
    end
  end

  defp validate_choice_item(_, key),
    do: {:error, "Choice option #{key} choices must have non-empty value and label."}

  @doc false
  # sobelow_skip ["Traversal.FileModule"]
  def safe_subdir(dir, rel) when is_binary(dir) and is_binary(rel) do
    with :ok <- check_rel_path(rel, "filesDir"),
         {:ok, full} <- resolve_inside(dir, rel) do
      case File.lstat(full) do
        {:ok, %File.Stat{type: :directory}} ->
          {:ok, full}

        {:ok, %File.Stat{type: :symlink}} ->
          {:error, "Symlinks inside template packages are not allowed."}

        _ ->
          {:error, "filesDir #{inspect(rel)} does not exist in template package."}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp opt_files_dir(nil, dir) do
    default = Path.join(dir, "files")

    case File.lstat(default) do
      {:ok, %File.Stat{type: :symlink}} ->
        {:error, "Symlinks inside template packages are not allowed."}

      {:ok, %File.Stat{type: :directory}} ->
        {:ok, "files"}

      _ ->
        {:ok, nil}
    end
  end

  defp opt_files_dir(path, dir) when is_binary(path) do
    with {:ok, _full} <- safe_subdir(dir, path) do
      {:ok, path}
    end
  end

  defp opt_files_dir(_, _), do: {:error, "filesDir must be a relative path string."}

  # sobelow_skip ["Traversal.FileModule"]
  defp resolve_inside(dir, rel) do
    root = Path.expand(dir)
    full = Path.expand(rel, root)

    cond do
      not (full == root or String.starts_with?(full, root <> "/")) ->
        {:error, "Path escapes template package."}

      symlink_in_path?(root, rel) ->
        {:error, "Symlinks inside template packages are not allowed."}

      true ->
        {:ok, full}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp symlink_in_path?(root, rel) do
    rel
    |> Path.split()
    |> Enum.reduce_while(root, fn seg, acc ->
      next = Path.join(acc, seg)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, :symlink}
        _ -> {:cont, next}
      end
    end) == :symlink
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp revision(dir) do
    case File.dir?(dir) do
      false ->
        nil

      true ->
        hash =
          dir
          |> walk_files()
          |> Enum.sort()
          |> Enum.reduce(:crypto.hash_init(:sha256), fn full, acc ->
            rel = Path.relative_to(full, dir)

            case File.read(full) do
              {:ok, data} ->
                acc
                |> :crypto.hash_update(rel)
                |> :crypto.hash_update(<<0>>)
                |> :crypto.hash_update(data)
                |> :crypto.hash_update(<<0>>)

              _ ->
                acc
            end
          end)
          |> :crypto.hash_final()
          |> Base.encode16(case: :lower)

        String.slice(hash, 0, 16)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp walk_files(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          full = Path.join(dir, entry)

          case File.lstat(full) do
            {:ok, %File.Stat{type: :regular}} -> [full]
            {:ok, %File.Stat{type: :directory}} -> walk_files(full)
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp content_type(path) do
    case path |> Path.extname() |> String.downcase() do
      ".svg" -> "image/svg+xml"
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".webp" -> "image/webp"
      ".json" -> "application/json"
      ".toml" -> "text/plain; charset=utf-8"
      ".md" -> "text/markdown; charset=utf-8"
      _ -> "application/octet-stream"
    end
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, val), do: Map.put(map, key, val)
end
