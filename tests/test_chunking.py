import time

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


def test_roman_numeral_chapter_headings() -> None:
    text = "Intro.\n\nCHAPTER IV. The Storm\n\nBody four.\n\nCHAPTER V\n\nBody five."
    parts = split_text(text, max_chars=1000)
    assert [p.title for p in parts] == ["Front Matter", "CHAPTER IV. The Storm", "CHAPTER V"]


def test_no_chapters_falls_back_to_single_part() -> None:
    parts = split_text("Just some prose with no headings at all.", max_chars=1000)
    assert len(parts) == 1
    assert parts[0].title == "Part"


def test_whole_mode_respects_max_chars() -> None:
    text = ("Para one is here. " * 30) + "\n\n" + ("Para two is here. " * 30)
    parts = split_text(text, mode="whole", max_chars=200)
    assert len(parts) > 1
    # size-based splitting must never emit a chunk exceeding the cap
    assert all(len(p.text) <= 200 for p in parts)


def test_part_indices_are_sequential() -> None:
    text = "Preface\n\nCHAPTER 1\n\nA.\n\nCHAPTER 2\n\nB.\n\nCHAPTER 3\n\nC."
    parts = split_text(text, max_chars=1000)
    assert [p.index for p in parts] == list(range(1, len(parts) + 1))


def test_empty_input_does_not_crash() -> None:
    for mode in ("whole", "chapters", "size"):
        parts = split_text("", mode=mode)
        # exactly one (empty) part, never an exception
        assert len(parts) == 1


def test_chapter_regex_no_catastrophic_backtracking() -> None:
    pathological = "Chapter " + ("I" * 200) + " " + ("a " * 4000)
    start = time.time()
    split_text(pathological, max_chars=100000)
    assert time.time() - start < 1.0


def test_oversize_chapter_chunk_is_labeled() -> None:
    body = "Sentence here. " * 80  # one big chapter body, forces multiple sub-chunks
    text = f"CHAPTER 1\n\n{body}"
    parts = split_text(text, mode="chapters", max_chars=200)
    assert len(parts) > 1
    # multi-chunk chapters get a parenthetical index suffix
    assert parts[0].title.startswith("CHAPTER 1")
    assert "(1)" in parts[0].title
