defmodule Hello.LlmTest do
  use ExUnit.Case, async: true
  doctest Hello.Llm

  test "follow-up lists the 0.5B model writes" do
    text =
      "1. What is the primary difference?\n   2. How does it differ in memory management?\n   3. What are some advantages?"

    assert Hello.Llm.questions(text) == [
             "What is the primary difference?",
             "How does it differ in memory management?",
             "What are some advantages?"
           ]
  end
end
