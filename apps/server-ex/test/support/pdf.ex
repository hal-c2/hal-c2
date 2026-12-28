defmodule HalC2.Test.Pdf do
  @moduledoc """
  Small PDFs for tests, made in memory: `bytes(3)` has three blank pages.

    * `packed: true` keeps the pages in a compressed object stream, as most writers do;
    * `size: bytes` fills the file up to exactly that size.
  """

  def bytes(pages, opts \\ []) do
    kids = Enum.map_join(1..pages, " ", &"#{&1 + 2} 0 R")

    objects =
      [
        {1, "<< /Type /Catalog /Pages 2 0 R >>"},
        {2, "<< /Type /Pages /Kids [#{kids}] /Count #{pages} >>"}
      ] ++
        for n <- 1..pages,
            do: {n + 2, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>"}

    body = if opts[:packed], do: [packed(objects, pages + 3)], else: Enum.map(objects, &object/1)
    made = file(body, pages, nil)

    case opts[:size] do
      nil -> made
      size -> sized(body, pages, size, size - byte_size(made))
    end
  end

  # What the filler's own object takes differs by the digits of its length.
  defp sized(body, pages, size, filler) do
    made = file(body, pages, filler)

    case byte_size(made) - size do
      0 -> made
      over -> sized(body, pages, size, filler - over)
    end
  end

  defp file(body, pages, filler) do
    filler =
      if filler,
        do: [object({pages + 4, stream("", String.duplicate("0", filler))})],
        else: []

    IO.iodata_to_binary([
      "%PDF-1.7\n",
      body,
      filler,
      "trailer\n<< /Root 1 0 R >>\nstartxref\n0\n%%EOF\n"
    ])
  end

  defp object({number, body}), do: "#{number} 0 obj\n#{body}\nendobj\n"

  defp packed(objects, number) do
    {index, _} =
      Enum.map_reduce(objects, 0, fn {n, body}, at ->
        {"#{n} #{at} ", at + byte_size(body) + 1}
      end)

    index = Enum.join(index)
    held = index <> Enum.map_join(objects, "", fn {_, body} -> body <> "\n" end)

    dict = "/Type /ObjStm /N #{length(objects)} /First #{byte_size(index)} /Filter /FlateDecode "
    object({number, stream(dict, :zlib.compress(held))})
  end

  defp stream(dict, data),
    do: "<< #{dict}/Length #{byte_size(data)} >>\nstream\n#{data}\nendstream"
end
