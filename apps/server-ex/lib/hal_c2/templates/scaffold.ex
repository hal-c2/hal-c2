defmodule HalC2.Templates.Scaffold do
  @moduledoc """
  Creates a new HAL-C2 project from an app template package (`templates.createApp`).

  Handles:
    1. Validating app name, target directory, and template options.
    2. Atomically claiming a fresh project folder under `<MC_DATA>/projects/<slug>`
       (or an explicit non-existing / empty directory).
    3. Copying & interpolating starter files from `files/`, generating fallback
       `mise.toml`, `AGENTS.md`, `CLAUDE.md`, and `README.md` when omitted.
    4. Optionally running `mise` bootstrap commands (`mise trust`, `mise install`,
       `mise skills sync`) with structured per-step status (bundled templates only).
    5. Running `git init` and an initial commit (non-fatal on commit failure).
    6. Registering the project in `HalC2.Projects` (rolling back on failure) and
       composing the `initialPrompt` combining template guidance with the user's
       build instructions.
  """

  import Bitwise, only: [band: 2]

  alias HalC2.{Command, Executable, NewProjects, Paths, Projects}
  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.Templates.Package

  @max_name 120
  @max_error 200
  @git_timeout 30_000
  @bootstrap_timeout 120_000
  @scaffold_lock ".hal-c2-scaffold.lock"
  @default_setup_commands ["mise trust", "mise install", "mise skills sync"]

  @doc """
  Creates an app project from `%{manifest: manifest, dir: template_dir}` (and
  optional `bundled?: boolean`) using `input` (`name`, optional `prompt`,
  `directory`, `options`, `runBootstrap`).
  """
  def create(%{manifest: manifest, dir: template_dir} = record, input) when is_map(input) do
    bundled? = Map.get(record, :bundled?, false)

    with {:ok, name} <- validate_name(input["name"]),
         {:ok, prompt} <- validate_prompt(input["prompt"]),
         {:ok, options} <- resolve_options(manifest.options, input["options"]),
         {:ok, run_bootstrap?} <- validate_bootstrap_flag(input["runBootstrap"]),
         {:ok, folder, created_dir?} <- claim_folder(name, input["directory"]) do
      effects = collect_option_effects(manifest.options, options)
      vars = template_vars(name, manifest, options, effects)

      case write_project(folder, template_dir, manifest, vars, prompt, effects) do
        {:ok, written_files} ->
          # Run bootstrap before git init so synced skill files are captured in
          # the initial commit rather than leaving the fresh workspace dirty.
          bootstrap =
            cond do
              not run_bootstrap? ->
                skipped_bootstrap(folder, manifest, effects, "Skipped by request.")

              not bundled? ->
                skipped_bootstrap(
                  folder,
                  manifest,
                  effects,
                  "Skipped automatic mise bootstrap for user-installed template; review mise.toml and run mise trust && mise install manually."
                )

              true ->
                run_bootstrap(folder, manifest, effects)
            end

          release_scaffold_lock(folder)

          case init_repo(folder) do
            {:ok, commit_error} ->
              case register_project(folder, name) do
                {:ok, project} ->
                  result = %{
                    "projectId" => project["id"],
                    "workspaceRoot" => folder,
                    "title" => project["title"],
                    "templateId" => manifest.id,
                    "initialPrompt" => compose_initial_prompt(name, manifest, options, prompt),
                    "bootstrap" => bootstrap
                  }

                  {:ok,
                   if(commit_error,
                     do: Map.put(result, "commitError", commit_error),
                     else: result
                   )}

                {:error, reason} ->
                  rollback(folder, created_dir?, written_files, true)
                  {:error, reason}
              end

            {:error, reason} ->
              rollback(folder, created_dir?, written_files, true)
              {:error, reason}
          end

        {:error, reason, written_files} ->
          rollback(folder, created_dir?, written_files, false)
          {:error, reason}
      end
    end
  end

  @doc "Resolves template options against manifest declarations, filling defaults."
  def resolve_options(declared, nil), do: resolve_options(declared, %{})

  def resolve_options(declared, %{} = provided) do
    declared_by_key = Map.new(declared, &{&1["key"], &1})

    unknown =
      provided
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(declared_by_key, &1))

    if unknown != [] do
      {:error, "Unknown template option(s): #{Enum.join(unknown, ", ")}"}
    else
      Enum.reduce_while(declared, {:ok, %{}}, fn opt, {:ok, acc} ->
        key = opt["key"]
        raw = Map.get(provided, key, opt["default"])

        case coerce_option(opt, raw) do
          {:ok, val} -> {:cont, {:ok, Map.put(acc, key, val)}}
          {:error, msg} -> {:halt, {:error, msg}}
        end
      end)
    end
  end

  def resolve_options(_declared, _), do: {:error, "options must be an object."}

  @doc "Composes the first-thread prompt combining template stack/guidance + selected option instructions + user instructions."
  def compose_initial_prompt(name, manifest, options, user_prompt) do
    stack = manifest.stack
    system_guidance = get_in(manifest.instructions || %{}, ["system"])
    effects = collect_option_effects(manifest.options, options)

    option_lines =
      manifest.options
      |> Enum.map(fn opt ->
        key = opt["key"]
        val = Map.get(options, key)
        label = Map.get(effects.labels, key)

        if label && label != format_option_value(val) do
          "- **#{opt["label"]}** (`#{key}`): #{label} (`#{format_option_value(val)}`)"
        else
          "- **#{opt["label"]}** (`#{key}`): `#{format_option_value(val)}`"
        end
      end)

    merged_skills =
      Map.merge(get_in(manifest.mise || %{}, ["skills"]) || %{}, effects.mise_skills)

    skills =
      if map_size(merged_skills) > 0 do
        merged_skills |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "`#{k}` (`#{v}`)" end)
      else
        nil
      end

    extra_tools =
      if map_size(effects.mise_tools) > 0 do
        effects.mise_tools
        |> Enum.sort()
        |> Enum.map_join(", ", fn {k, v} -> "`#{k}@#{v}`" end)
      else
        nil
      end

    option_instructions_md = render_option_instructions(effects.instructions)

    sections =
      [
        "# Build #{name}",
        "",
        "This project was created from the **#{manifest.name}** (`#{manifest.id}` v#{manifest.version}) app template.",
        "",
        "## Stack",
        "- **Summary**: #{stack["summary"]}",
        if(stack["runtime"], do: "- **Runtime**: #{stack["runtime"]}"),
        if(stack["framework"], do: "- **Framework**: #{stack["framework"]}"),
        if(stack["ui"], do: "- **UI**: #{stack["ui"]}"),
        if(is_list(stack["libraries"]) and stack["libraries"] != [],
          do: "- **Libraries**: #{Enum.join(stack["libraries"], ", ")}"
        ),
        if(skills, do: "- **Agent Skills**: #{skills}"),
        if(extra_tools, do: "- **Additional Option Tools (`mise`)**: #{extra_tools}"),
        if(option_lines != [],
          do: "\n## Selected Template Options\n" <> Enum.join(option_lines, "\n")
        ),
        if(option_instructions_md != "",
          do: "\n## Configuration & Provider Instructions\n" <> option_instructions_md
        ),
        if(is_binary(system_guidance) and String.trim(system_guidance) != "",
          do: "\n## Template Guidance\n#{String.trim(system_guidance)}"
        ),
        "\n## Project Workflow\n" <>
          "- Read `AGENTS.md` and `mise.toml` first.\n" <>
          "- Ensure `mise trust`, `mise install`, and `mise skills sync` have run so pinned tools and skills in `.agents/skills/` are active.\n" <>
          "- Build in small, testable vertical slices and keep `mise run check` passing.",
        if(user_prompt != "",
          do: "\n## What to Build (User Instructions)\n#{user_prompt}",
          else:
            "\n## Next Step\nAsk the user what they would like #{name} to do and propose a concise first milestone."
        )
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(sections, "\n")
  end

  @doc "Renders `{{var}}` placeholders in a UTF-8 string."
  def render_text(content, vars) when is_binary(content) and is_map(vars) do
    Regex.replace(~r/\{\{([a-zA-Z0-9_.-]+)\}\}/, content, fn full, key ->
      case Map.fetch(vars, key) do
        {:ok, val} -> val
        :error -> full
      end
    end)
  end

  # --- validation & naming ---------------------------------------------------

  defp validate_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" ->
        {:error, "App name is required."}

      String.length(trimmed) > @max_name ->
        {:error, "App name must be #{@max_name} characters or fewer."}

      String.match?(trimmed, ~r/[\x00-\x1f\x7f]/) ->
        {:error, "App name cannot contain control characters."}

      true ->
        {:ok, trimmed}
    end
  end

  defp validate_name(_), do: {:error, "App name is required."}

  defp validate_prompt(nil), do: {:ok, ""}
  defp validate_prompt(p) when is_binary(p), do: {:ok, String.trim(p)}
  defp validate_prompt(_), do: {:error, "prompt must be a string."}

  defp validate_bootstrap_flag(nil), do: {:ok, true}
  defp validate_bootstrap_flag(b) when is_boolean(b), do: {:ok, b}
  defp validate_bootstrap_flag(_), do: {:error, "runBootstrap must be a boolean."}

  defp coerce_option(%{"type" => "boolean", "key" => key}, val) do
    cond do
      is_boolean(val) -> {:ok, val}
      is_nil(val) -> {:ok, false}
      true -> {:error, "Option #{key} must be true or false."}
    end
  end

  defp coerce_option(%{"type" => "text", "key" => key}, val) do
    cond do
      is_binary(val) -> {:ok, val}
      is_nil(val) -> {:ok, ""}
      true -> {:error, "Option #{key} must be a string."}
    end
  end

  defp coerce_option(%{"type" => "choice", "key" => key, "choices" => choices}, val) do
    allowed = Enum.map(choices, & &1["value"])

    cond do
      is_nil(val) -> {:ok, hd(allowed)}
      is_binary(val) and val in allowed -> {:ok, val}
      true -> {:error, "Option #{key} must be one of: #{Enum.join(allowed, ", ")}."}
    end
  end

  defp collect_option_effects(declared, resolved) do
    Enum.reduce(
      declared,
      %{
        instructions: [],
        per_key_instructions: %{},
        labels: %{},
        mise_tools: %{},
        mise_skills: %{}
      },
      fn opt, acc ->
        key = opt["key"]
        val = Map.get(resolved, key)

        case opt["type"] do
          "choice" ->
            choice = Enum.find(opt["choices"] || [], &(&1["value"] == val))
            label = if(choice, do: choice["label"], else: format_option_value(val))
            ins = choice && non_empty_trimmed(choice["instructions"])
            tools = (choice && choice["miseTools"]) || %{}
            skills = (choice && choice["skills"]) || %{}

            acc
            |> put_in([:labels, key], label)
            |> maybe_add_instruction(key, opt["label"], label, ins)
            |> update_in([:mise_tools], &Map.merge(&1, tools))
            |> update_in([:mise_skills], &Map.merge(&1, skills))

          "boolean" ->
            if val == true do
              ins = non_empty_trimmed(opt["instructions"])
              tools = opt["miseTools"] || %{}
              skills = opt["skills"] || %{}

              acc
              |> put_in([:labels, key], "Enabled")
              |> maybe_add_instruction(key, opt["label"], "Enabled", ins)
              |> update_in([:mise_tools], &Map.merge(&1, tools))
              |> update_in([:mise_skills], &Map.merge(&1, skills))
            else
              ins = non_empty_trimmed(opt["instructionsWhenFalse"])

              acc
              |> put_in([:labels, key], "Disabled")
              |> maybe_add_instruction(key, opt["label"], "Disabled", ins)
            end

          "text" ->
            str = format_option_value(val) |> String.trim()

            ins =
              if str != "" do
                opt["instructions"]
                |> non_empty_trimmed()
                |> case do
                  nil -> nil
                  tmpl -> render_text(tmpl, %{"value" => str})
                end
              else
                nil
              end

            acc
            |> put_in([:labels, key], str)
            |> maybe_add_instruction(key, opt["label"], str, ins)

          _ ->
            acc
        end
      end
    )
    |> Map.update!(:instructions, &Enum.reverse/1)
  end

  defp maybe_add_instruction(acc, _key, _opt_label, _sel_label, nil), do: acc

  defp maybe_add_instruction(acc, key, opt_label, sel_label, text) do
    entry = %{key: key, option_label: opt_label, selection_label: sel_label, text: text}

    acc
    |> update_in([:instructions], &[entry | &1])
    |> put_in([:per_key_instructions, key], text)
  end

  defp non_empty_trimmed(s) when is_binary(s) do
    t = String.trim(s)
    if t == "", do: nil, else: t
  end

  defp non_empty_trimmed(_), do: nil

  defp render_option_instructions([]), do: ""

  defp render_option_instructions(entries) do
    Enum.map_join(entries, "\n\n", fn %{
                                        option_label: opt_label,
                                        selection_label: sel_label,
                                        text: text
                                      } ->
      heading =
        if sel_label != "" and sel_label != "Enabled" do
          "### #{opt_label}: #{sel_label}"
        else
          "### #{opt_label}"
        end

      "#{heading}\n\n#{text}"
    end)
  end

  defp template_vars(name, manifest, options, effects) do
    slug = NewProjects.folder_name(name)
    snake = slug |> String.replace("-", "_") |> ensure_elixir_atom()
    module = snake |> String.split("_", trim: true) |> Enum.map_join(&String.capitalize/1)

    base = %{
      "appName" => name,
      "appSlug" => slug,
      "appSnake" => snake,
      "appModule" => module,
      "templateId" => manifest.id,
      "templateName" => manifest.name,
      "templateVersion" => manifest.version,
      "optionInstructions" => render_option_instructions(effects.instructions)
    }

    Enum.reduce(options, base, fn {k, v}, acc ->
      acc
      |> Map.put("option.#{k}", format_option_value(v))
      |> Map.put("option.#{k}.label", Map.get(effects.labels, k, format_option_value(v)))
      |> Map.put("option.#{k}.instructions", Map.get(effects.per_key_instructions, k, ""))
    end)
  end

  defp ensure_elixir_atom(<<first, _::binary>> = s) when first in ?a..?z, do: s
  defp ensure_elixir_atom(s), do: "app_" <> s

  defp format_option_value(true), do: "true"
  defp format_option_value(false), do: "false"
  defp format_option_value(v) when is_binary(v), do: v
  defp format_option_value(v), do: to_string(v)

  # --- folder claiming -------------------------------------------------------

  # sobelow_skip ["Traversal.FileModule"]
  defp claim_folder(name, nil) do
    root = NewProjects.root()
    taken = MapSet.new(Projects.stored_roots())
    Paths.mkdir_private!(root)
    base = NewProjects.folder_name(name)

    1..100
    |> Stream.map(&Path.join(root, if(&1 == 1, do: base, else: "#{base}-#{&1}")))
    |> Stream.reject(&(&1 in taken))
    |> Enum.find_value(fn folder ->
      case File.mkdir(folder) do
        :ok ->
          case lock_claimed_dir(folder, true) do
            {:ok, _, _} = ok -> ok
            {:error, :contention, _msg} -> nil
            {:error, :other, msg} -> {:error, msg}
          end

        {:error, :eexist} ->
          nil

        {:error, reason} ->
          {:error, "Could not create project folder: #{inspect(reason)}"}
      end
    end) || {:error, "Could not create a folder for #{name}."}
  rescue
    error in File.Error ->
      {:error, "Could not create projects directory: #{:file.format_error(error.reason)}"}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp claim_folder(name, dir) when is_binary(dir) do
    cond do
      String.contains?(dir, <<0>>) ->
        {:error, "Invalid directory path."}

      String.trim(dir) == "" ->
        claim_folder(name, nil)

      true ->
        with {:ok, expanded} <- Projects.validate_new_folder(dir),
             :ok <- check_explicit_ancestors(expanded) do
          claim_validated_folder(expanded)
        end
    end
  end

  defp claim_folder(_name, _), do: {:error, "directory must be a path string."}

  # sobelow_skip ["Traversal.FileModule"]
  defp check_explicit_ancestors(expanded) do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} ->
        :ok

      _ ->
        if shared_replaceable_ancestor?(expanded) do
          {:error,
           "Refusing to scaffold into #{expanded} because the target or an ancestor directory is world-writable without the sticky bit."}
        else
          :ok
        end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp shared_replaceable_ancestor?(dir) do
    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory, mode: mode}}
      when is_integer(mode) and band(mode, 0o002) != 0 and band(mode, 0o1000) == 0 ->
        true

      _ ->
        parent = Path.dirname(dir)
        if parent == dir, do: false, else: shared_replaceable_ancestor?(parent)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp claim_validated_folder(expanded) do
    case File.lstat(expanded) do
      {:error, :enoent} ->
        with :ok <- File.mkdir_p(Path.dirname(expanded)),
             :ok <- File.mkdir(expanded) do
          case lock_claimed_dir(expanded, true) do
            {:ok, _, _} = ok -> ok
            {:error, _kind, msg} -> {:error, msg}
          end
        else
          {:error, reason} ->
            {:error, "Could not create directory #{expanded}: #{inspect(reason)}"}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, "Target path #{expanded} must not be a symbolic link."}

      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(expanded) do
          {:ok, []} ->
            case lock_claimed_dir(expanded, false) do
              {:ok, _, _} = ok -> ok
              {:error, _kind, msg} -> {:error, msg}
            end

          {:ok, _} ->
            {:error, "Target directory #{expanded} already exists and is not empty."}

          {:error, reason} ->
            {:error, "Could not inspect directory: #{inspect(reason)}"}
        end

      {:ok, _} ->
        {:error, "Target path #{expanded} exists and is not a directory."}

      {:error, reason} ->
        {:error, "Could not access directory #{expanded}: #{inspect(reason)}"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp lock_claimed_dir(expanded, created_dir?) do
    lock_path = Path.join(expanded, @scaffold_lock)

    case File.open(lock_path, [:write, :exclusive]) do
      {:ok, io} ->
        File.close(io)

        case File.ls(expanded) do
          {:ok, [@scaffold_lock]} ->
            {:ok, expanded, created_dir?}

          {:ok, _} ->
            File.rm(lock_path)
            if created_dir?, do: _ = File.rmdir(expanded)
            {:error, :contention, "Target directory #{expanded} already exists and is not empty."}

          {:error, reason} ->
            File.rm(lock_path)
            if created_dir?, do: _ = File.rmdir(expanded)
            {:error, :other, "Could not inspect directory: #{inspect(reason)}"}
        end

      {:error, :eexist} ->
        if created_dir?, do: _ = File.rmdir(expanded)
        {:error, :contention, "Target directory #{expanded} already exists and is not empty."}

      {:error, reason} ->
        if created_dir?, do: _ = File.rmdir(expanded)
        {:error, :other, "Could not lock target directory #{expanded}: #{inspect(reason)}"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp release_scaffold_lock(folder) do
    File.rm(Path.join(folder, @scaffold_lock))
    :ok
  end

  # --- scaffolding files -----------------------------------------------------

  # sobelow_skip ["Traversal.FileModule"]
  defp write_project(folder, template_dir, manifest, vars, user_prompt, effects) do
    files_from_template =
      case manifest.files_dir do
        nil ->
          {:ok, [], MapSet.new()}

        rel_dir ->
          case Package.safe_subdir(template_dir, rel_dir) do
            {:ok, src_root} -> copy_template_tree(src_root, folder, vars)
            {:error, reason} -> {:error, reason, []}
          end
      end

    case files_from_template do
      {:error, reason, partial_copied} ->
        {:error, reason, partial_copied}

      {:ok, copied, raw_placeholders} ->
        case patch_copied_files(folder, copied, raw_placeholders, effects) do
          {:error, reason} ->
            {:error, reason, copied}

          :ok ->
            existing = MapSet.new(copied)
            extras = generate_fallbacks(manifest, vars, user_prompt, existing, effects)

            written_extras =
              Enum.reduce_while(extras, {:ok, []}, fn {rel, content}, {:ok, acc} ->
                target = Path.join(folder, rel)

                with :ok <- File.mkdir_p(Path.dirname(target)),
                     :ok <- write_exclusive_file(target, content) do
                  {:cont, {:ok, [rel | acc]}}
                else
                  {:error, :created, reason} ->
                    {:halt,
                     {:error, "Could not write #{rel}: #{inspect(reason)}",
                      Enum.reverse([rel | acc])}}

                  {:error, :not_created, reason} ->
                    {:halt,
                     {:error, "Could not write #{rel}: #{inspect(reason)}", Enum.reverse(acc)}}

                  {:error, reason} ->
                    {:halt,
                     {:error, "Could not write #{rel}: #{inspect(reason)}", Enum.reverse(acc)}}
                end
              end)

            case written_extras do
              {:ok, extra_paths} ->
                {:ok, copied ++ Enum.reverse(extra_paths)}

              {:error, reason, partial_extras} ->
                {:error, reason, copied ++ partial_extras}
            end
        end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp copy_template_tree(src_root, dst_root, vars) do
    case collect_regular_files(src_root, src_root) do
      {:error, reason} ->
        {:error, reason, []}

      {:ok, files} ->
        case Enum.find(files, fn {_src, rel} -> contains_git_segment?(rel) end) do
          {_src, bad_rel} ->
            {:error, "Template files cannot contain a .git path (#{bad_rel}).", []}

          nil ->
            files
            |> Enum.reduce_while({:ok, [], MapSet.new()}, fn {src, rel}, {:ok, acc, ph_acc} ->
              dst = Path.join(dst_root, rel)

              with :ok <- File.mkdir_p(Path.dirname(dst)),
                   {:ok, raw} <- File.read(src),
                   out = if(String.valid?(raw), do: render_for_path(rel, raw, vars), else: raw),
                   :ok <- write_exclusive_file(dst, out) do
                ph_next =
                  if String.valid?(raw) and String.contains?(raw, "{{optionInstructions}}"),
                    do: MapSet.put(ph_acc, rel),
                    else: ph_acc

                {:cont, {:ok, [rel | acc], ph_next}}
              else
                {:error, :created, reason} ->
                  {:halt,
                   {:error, "Could not copy template file #{rel}: #{inspect(reason)}",
                    Enum.reverse([rel | acc])}}

                {:error, :not_created, reason} ->
                  {:halt,
                   {:error, "Could not copy template file #{rel}: #{inspect(reason)}",
                    Enum.reverse(acc)}}

                {:error, reason} ->
                  {:halt,
                   {:error, "Could not copy template file #{rel}: #{inspect(reason)}",
                    Enum.reverse(acc)}}
              end
            end)
            |> case do
              {:ok, paths, ph_set} -> {:ok, Enum.reverse(paths), ph_set}
              err -> err
            end
        end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_exclusive_file(dest, content) do
    case :file.open(dest, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        write_res = :file.write(io, content)
        close_res = :file.close(io)

        case {write_res, close_res} do
          {:ok, :ok} -> :ok
          {{:error, reason}, _} -> {:error, :created, reason}
          {:ok, {:error, reason}} -> {:error, :created, reason}
        end

      {:error, reason} ->
        {:error, :not_created, reason}
    end
  end

  defp contains_git_segment?(rel) do
    rel
    |> Path.split()
    |> Enum.any?(fn seg -> String.downcase(seg) == ".git" end)
  end

  defp render_for_path(rel, content, vars) do
    ext = rel |> Path.extname() |> String.downcase()

    cond do
      ext in [".json", ".qml", ".ljos", ".js", ".ts"] ->
        escaped_vars = Map.new(vars, fn {k, v} -> {k, escape_double_quoted(v)} end)
        render_text(content, escaped_vars)

      ext in [".ex", ".exs"] ->
        escaped_vars = Map.new(vars, fn {k, v} -> {k, escape_elixir_double_quoted(v)} end)
        render_text(content, escaped_vars)

      true ->
        render_text(content, vars)
    end
  end

  defp escape_double_quoted(val) when is_binary(val) do
    encoded = JSON.encode!(val)
    binary_part(encoded, 1, byte_size(encoded) - 2)
  end

  defp escape_elixir_double_quoted(val) when is_binary(val) do
    val
    |> escape_double_quoted()
    |> String.replace("\#{", "\\\#{")
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp patch_copied_files(folder, copied, raw_placeholders, effects) do
    copied_set = MapSet.new(copied)
    option_md = render_option_instructions(effects.instructions)

    with :ok <- maybe_append_agents_instructions(folder, copied_set, raw_placeholders, option_md),
         :ok <- maybe_patch_mise_toml(folder, copied_set, effects) do
      :ok
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp maybe_append_agents_instructions(folder, copied_set, raw_placeholders, option_md) do
    if option_md != "" and MapSet.member?(copied_set, "AGENTS.md") and
         not MapSet.member?(raw_placeholders, "AGENTS.md") do
      path = Path.join(folder, "AGENTS.md")

      with {:ok, existing} <- File.read(path),
           updated =
             String.trim_trailing(existing) <>
               "\n\n## Selected Configuration & Provider Instructions\n\n" <>
               option_md <> "\n",
           :ok <- File.write(path, updated) do
        :ok
      else
        {:error, reason} -> {:error, "Could not update AGENTS.md: #{inspect(reason)}"}
      end
    else
      :ok
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp maybe_patch_mise_toml(folder, copied_set, effects) do
    has_additions? = map_size(effects.mise_tools) > 0 or map_size(effects.mise_skills) > 0

    if has_additions? and MapSet.member?(copied_set, "mise.toml") do
      path = Path.join(folder, "mise.toml")

      with {:ok, existing} <- File.read(path),
           updated =
             existing
             |> merge_toml_section("tools", effects.mise_tools)
             |> merge_toml_section("skills", effects.mise_skills)
             |> ensure_mise_experimental(effects.mise_skills),
           :ok <- File.write(path, updated) do
        :ok
      else
        {:error, reason} -> {:error, "Could not update mise.toml: #{inspect(reason)}"}
      end
    else
      :ok
    end
  end

  defp ensure_mise_experimental(content, skills) when map_size(skills) == 0, do: content

  defp ensure_mise_experimental(content, _skills) do
    merge_toml_section(content, "settings", %{"experimental" => true})
  end

  @doc false
  def merge_toml_section(content, _section, map) when map_size(map) == 0, do: content

  def merge_toml_section(content, section, additions) do
    header = "[#{section}]"
    lines = String.split(content, "\n")

    case find_toml_section(lines, section) do
      {header_idx, end_idx} ->
        section_lines = Enum.slice(lines, (header_idx + 1)..end_idx//1)

        existing_keys =
          section_lines
          |> Enum.reduce(MapSet.new(), fn line, acc ->
            case extract_toml_key(line) do
              {:ok, key} -> MapSet.put(acc, key)
              :none -> acc
            end
          end)

        missing =
          additions
          |> Enum.sort()
          |> Enum.reject(fn {k, _v} -> MapSet.member?(existing_keys, k) end)
          |> Enum.map(fn {k, v} -> "#{toml_key(k)} = #{JSON.encode!(v)}" end)

        case missing do
          [] ->
            content

          extra ->
            # Insert right after the last non-blank line in the section (or header if empty).
            insert_after =
              section_lines
              |> Enum.with_index(header_idx + 1)
              |> Enum.filter(fn {line, _idx} -> String.trim(line) != "" end)
              |> List.last()
              |> case do
                {_line, idx} -> idx
                nil -> header_idx
              end

            {before, after_lines} = Enum.split(lines, insert_after + 1)
            Enum.join(before ++ extra ++ after_lines, "\n")
        end

      nil ->
        formatted =
          additions
          |> Enum.sort()
          |> Enum.map(fn {k, v} -> "#{toml_key(k)} = #{JSON.encode!(v)}" end)

        String.trim_trailing(content) <>
          "\n\n" <> header <> "\n" <> Enum.join(formatted, "\n") <> "\n"
    end
  end

  defp find_toml_section(lines, section) do
    header_re = ~r/^\[#{Regex.escape(section)}\](?:\s*#.*)?$/
    any_header_re = ~r/^\[\[?[^\]]+\]\]?(?:\s*#.*)?$/

    header_idx =
      Enum.find_index(lines, fn line ->
        Regex.match?(header_re, String.trim(line))
      end)

    case header_idx do
      nil ->
        nil

      idx ->
        next_rel =
          lines
          |> Enum.drop(idx + 1)
          |> Enum.find_index(fn line -> Regex.match?(any_header_re, String.trim(line)) end)

        end_idx =
          case next_rel do
            nil -> length(lines) - 1
            rel -> idx + rel
          end

        {idx, end_idx}
    end
  end

  defp extract_toml_key(line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        :none

      true ->
        case Regex.run(~r/^("(?:\\.|[^"\\])+"|'[^']+'|[A-Za-z0-9_-]+)\s*=/, trimmed) do
          [_, raw_key] -> decode_toml_key(raw_key)
          _ -> :none
        end
    end
  end

  defp decode_toml_key("\"" <> _ = quoted) do
    case JSON.decode(quoted) do
      {:ok, key} when is_binary(key) -> {:ok, key}
      _ -> :none
    end
  end

  defp decode_toml_key("'" <> rest) do
    if String.ends_with?(rest, "'") do
      {:ok, binary_part(rest, 0, byte_size(rest) - 1)}
    else
      :none
    end
  end

  defp decode_toml_key(bare), do: {:ok, bare}

  # sobelow_skip ["Traversal.FileModule"]
  defp collect_regular_files(dir, root) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
          full = Path.join(dir, entry)

          case File.lstat(full) do
            {:ok, %File.Stat{type: :regular}} ->
              {:cont, {:ok, [{full, Path.relative_to(full, root)} | acc]}}

            {:ok, %File.Stat{type: :directory}} ->
              case collect_regular_files(full, root) do
                {:ok, nested} -> {:cont, {:ok, Enum.reverse(nested, acc)}}
                {:error, reason} -> {:halt, {:error, reason}}
              end

            {:ok, _} ->
              {:cont, {:ok, acc}}

            {:error, reason} ->
              {:halt,
               {:error,
                "Could not inspect template source #{Path.relative_to(full, root)}: #{inspect(reason)}"}}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          err -> err
        end

      {:error, reason} ->
        {:error, "Could not read template source directory #{dir}: #{inspect(reason)}"}
    end
  end

  defp generate_fallbacks(manifest, vars, user_prompt, existing, effects) do
    merged_mise = merge_mise_effects(manifest.mise, effects)

    []
    |> maybe_add("mise.toml", existing, fn -> render_mise_toml(merged_mise) end)
    |> maybe_add("AGENTS.md", existing, fn -> render_agents_md(manifest, vars, effects) end)
    |> maybe_add("CLAUDE.md", existing, fn ->
      "See [AGENTS.md](./AGENTS.md) for stack, architecture, skills, and verification instructions.\n"
    end)
    |> maybe_add("README.md", existing, fn -> render_readme(manifest, vars, user_prompt) end)
    |> Enum.reverse()
  end

  defp merge_mise_effects(nil, %{mise_tools: t, mise_skills: s})
       when map_size(t) == 0 and map_size(s) == 0,
       do: nil

  defp merge_mise_effects(mise, %{mise_tools: extra_tools, mise_skills: extra_skills}) do
    base = mise || %{}

    base
    |> Map.put("tools", Map.merge(base["tools"] || %{}, extra_tools))
    |> Map.put("skills", Map.merge(base["skills"] || %{}, extra_skills))
  end

  defp maybe_add(acc, rel, existing, fun) do
    if MapSet.member?(existing, rel) do
      acc
    else
      case fun.() do
        nil -> acc
        content -> [{rel, content} | acc]
      end
    end
  end

  defp render_mise_toml(nil), do: nil

  defp render_mise_toml(%{} = mise) do
    tools = mise["tools"] || %{}
    skills = mise["skills"] || %{}
    tasks = mise["tasks"] || %{}

    if map_size(tools) == 0 and map_size(skills) == 0 and map_size(tasks) == 0 do
      nil
    else
      parts =
        [
          if(map_size(skills) > 0, do: "[settings]\nexperimental = true\n"),
          render_toml_table("tools", tools),
          render_toml_table("skills", skills),
          render_toml_table("tasks", tasks)
        ]
        |> Enum.reject(&is_nil/1)

      Enum.join(parts, "\n") <> "\n"
    end
  end

  defp render_toml_table(_name, map) when map_size(map) == 0, do: nil

  defp render_toml_table(name, map) do
    lines =
      map
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> "#{toml_key(k)} = #{JSON.encode!(v)}" end)

    "[#{name}]\n" <> Enum.join(lines, "\n") <> "\n"
  end

  defp toml_key(key) do
    if Regex.match?(~r/^[A-Za-z0-9_-]+$/, key), do: key, else: JSON.encode!(key)
  end

  defp render_agents_md(manifest, vars, effects) do
    option_md = render_option_instructions(effects.instructions)

    base =
      case get_in(manifest.instructions || %{}, ["agentsMd"]) do
        custom when is_binary(custom) and custom != "" ->
          rendered = render_text(custom, vars)

          if option_md != "" and not String.contains?(custom, "{{optionInstructions}}") do
            String.trim_trailing(rendered) <>
              "\n\n## Selected Configuration & Provider Instructions\n\n" <> option_md <> "\n"
          else
            rendered
          end

        _ ->
          option_section =
            if option_md != "",
              do: "\n## Selected Configuration & Provider Instructions\n\n#{option_md}\n",
              else: ""

          """
          # #{vars["appName"]}

          Created from the **#{manifest.name}** (`#{manifest.id}` v#{manifest.version}) template.

          ## Stack

          - #{manifest.stack["summary"]}

          ## Environment

          - Tools, tasks, and agent skills are managed by `mise` (`mise.toml`).
          - Run `mise trust && mise install && mise skills sync` to prepare the environment.
          #{option_section}
          """
      end

    base
  end

  defp render_readme(manifest, vars, user_prompt) do
    goal =
      if user_prompt != "",
        do: "\n## Goal\n\n#{user_prompt}\n",
        else: ""

    """
    # #{vars["appName"]}

    Built with HAL-C2 using the **#{manifest.name}** template (`#{manifest.stack["summary"]}`).
    #{goal}
    ## Getting Started

    ```sh
    mise trust
    mise install
    mise skills sync
    ```
    """
  end

  # --- git & mise bootstrap --------------------------------------------------

  defp init_repo(folder) do
    case git(folder, ["init"]) do
      {:ok, _} ->
        case commit_initial(folder) do
          :ok -> {:ok, nil}
          {:error, msg} -> {:ok, msg}
        end

      {:error, msg} ->
        {:error, "Could not initialize git repository: #{msg}"}
    end
  end

  defp commit_initial(folder) do
    with {:ok, _} <- git(folder, ["add", "-A"]),
         {:ok, _} <- git(folder, ["commit", "-m", "Initial scaffold from HAL-C2 app template"]) do
      :ok
    end
  end

  defp git(folder, args) do
    case run_cmd("git", args, folder, @git_timeout) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {out, _}} -> {:error, last_line(out) || "git failed"}
      {:error, reason} -> {:error, UserFacingErrors.sanitize_failure(reason)}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp setup_commands(folder, manifest, effects) do
    case get_in(manifest.mise || %{}, ["setupCommands"]) do
      cmds when is_list(cmds) and cmds != [] ->
        cmds

      _ ->
        effective_mise = merge_mise_effects(manifest.mise, effects)
        has_mise_file? = File.regular?(Path.join(folder, "mise.toml"))
        if(effective_mise != nil or has_mise_file?, do: @default_setup_commands, else: [])
    end
  end

  defp skipped_bootstrap(folder, manifest, effects, reason) do
    Enum.map(setup_commands(folder, manifest, effects), fn cmd ->
      %{"command" => cmd, "status" => "skipped", "message" => reason}
    end)
  end

  defp run_bootstrap(folder, manifest, effects) do
    commands = setup_commands(folder, manifest, effects)

    cond do
      commands == [] ->
        []

      is_nil(Executable.find("mise")) ->
        skipped_bootstrap(folder, manifest, effects, "mise is not installed on this machine.")

      true ->
        Enum.map(commands, &run_one_bootstrap(folder, &1))
    end
  end

  # Only executes allow-listed `mise` subcommands so a malicious template cannot
  # run arbitrary shell commands during scaffolding.
  defp run_one_bootstrap(folder, cmd) do
    case parse_safe_mise_command(cmd) do
      {:ok, args} ->
        case run_cmd("mise", args, folder, @bootstrap_timeout) do
          {:ok, {_out, 0}} ->
            %{"command" => cmd, "status" => "ok", "message" => nil}

          {:ok, {out, code}} ->
            %{
              "command" => cmd,
              "status" => "failed",
              "message" => last_line(out) || "Exited with status #{code}"
            }

          {:error, reason} ->
            %{
              "command" => cmd,
              "status" => "failed",
              "message" => UserFacingErrors.sanitize_failure(reason)
            }
        end

      :refused ->
        %{
          "command" => cmd,
          "status" => "skipped",
          "message" => "Only safe mise trust/install/skills sync commands run automatically."
        }
    end
  end

  defp run_cmd(program, args, cd, timeout_ms) do
    case Command.run(program, args, cd: cd, timeout: timeout_ms, output: :truncate) do
      {:ok, %{code: code, stdout: stdout, stderr: stderr}} ->
        combined =
          case {stdout, stderr} do
            {"", s} -> s
            {s, ""} -> s
            {out, err} -> out <> "\n" <> err
          end

        {:ok, {combined, code}}

      {:error, {_reason, msg}} ->
        {:error, msg}
    end
  end

  defp parse_safe_mise_command(cmd) when is_binary(cmd) do
    case String.split(String.trim(cmd)) do
      ["mise", "trust"] -> {:ok, ["trust", "--yes"]}
      ["mise", "trust", "--yes"] -> {:ok, ["trust", "--yes"]}
      ["mise", "install"] -> {:ok, ["install"]}
      ["mise", "skills", "sync"] -> {:ok, ["skills", "sync"]}
      _ -> :refused
    end
  end

  defp parse_safe_mise_command(_), do: :refused

  defp last_line(output) do
    line =
      output
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> List.last()

    line && line |> UserFacingErrors.sanitize_failure() |> String.slice(0, @max_error)
  end

  # --- project registration & rollback ---------------------------------------

  defp register_project(folder, name) do
    id = HalC2.Environment.uuid4()

    with {:ok, project} <-
           Projects.mutate_for_client(%{
             "type" => "project.create",
             "projectId" => id,
             "title" => name,
             "workspaceRoot" => folder
           }) do
      HalC2.Streams.flush_shell(id)
      {:ok, project}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp rollback(folder, true, _written_files, _git_created?) do
    Paths.remove_tree(folder)
    :ok
  end

  # When scaffolding into an existing empty folder, remove only the lock file,
  # `.git` (if `init_repo/1` ran), the files recorded as written by the
  # scaffolder, and any empty directories those files lived under. Unrecognized
  # files created outside the scaffolder are preserved.
  # sobelow_skip ["Traversal.FileModule"]
  defp rollback(folder, false, written_files, git_created?) do
    release_scaffold_lock(folder)

    if git_created? do
      Paths.remove_tree(Path.join(folder, ".git"))
    end

    Enum.each(written_files, fn rel ->
      _ = File.rm(Path.join(folder, rel))
    end)

    written_files
    |> Enum.flat_map(&ancestor_rel_dirs/1)
    |> Enum.uniq()
    |> Enum.sort_by(fn rel -> -length(Path.split(rel)) end)
    |> Enum.each(fn rel_dir ->
      _ = File.rmdir(Path.join(folder, rel_dir))
    end)

    :ok
  end

  defp ancestor_rel_dirs(rel) do
    case Path.dirname(rel) do
      "." ->
        []

      dir ->
        dir
        |> Path.split()
        |> Enum.scan(fn seg, acc -> Path.join(acc, seg) end)
    end
  end
end
