from dataqa.tools import available


def test_available_reports_each_tool():
    result = available()
    assert set(result) == {"data_designer", "synthtexteval"}
    assert all(isinstance(v, bool) for v in result.values())
