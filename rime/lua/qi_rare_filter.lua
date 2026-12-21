-- U+30000 及以上的单字常缺字形。8105.dict.yaml 中唯一例外是 𰻝 (U+30EDD)。
return function(input)
  for cand in input:iter() do
    local text = cand.text
    -- 这些码位的 UTF-8 均为四字节；四字节的多字词首码位必然较小。
    if #text ~= 4 or utf8.codepoint(text) < 0x30000 or text == "𰻝" then
      yield(cand)
    end
  end
end
