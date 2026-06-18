from readalong.chunking import split_text


def test_split_by_chapter_and_size() -> None:
    text = "Preface\n\nCHAPTER 1\n\nA first paragraph.\n\nCHAPTER 2\n\nA second paragraph."
    parts = split_text(text, max_chars=100)
    assert [part.title for part in parts] == ["Front Matter", "CHAPTER 1", "CHAPTER 2"]
    assert parts[1].text.startswith("CHAPTER 1")


def test_size_split_long_paragraph() -> None:
    text = "One sentence. " * 100
    parts = split_text(text, mode="size", max_chars=80)
    assert len(parts) > 1
    assert all(part.text for part in parts)
