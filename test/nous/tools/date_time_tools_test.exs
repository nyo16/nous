defmodule Nous.Tools.DateTimeToolsTest do
  use ExUnit.Case, async: true

  alias Nous.Tools.DateTimeTools

  @weekdays ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)

  # The "current_*" functions read the wall clock, so these assert the shape
  # and internal consistency of each result, never a specific instant.

  describe "current_date/2" do
    for {format, pattern} <- [
          {"iso8601", ~S"^\d{4}-\d{2}-\d{2}$"},
          {"us", ~S"^\d{2}/\d{2}/\d{4}$"},
          {"eu", ~S"^\d{2}/\d{2}/\d{4}$"},
          {"full", ~S"^[A-Z][a-z]+day, [A-Z][a-z]+ \d{1,2}, \d{4}$"},
          {"short", ~S"^[A-Z][a-z]{2} \d{1,2}, \d{4}$"},
          {"no-such-format", ~S"^\d{4}-\d{2}-\d{2}$"}
        ] do
      test "format #{format}" do
        result = DateTimeTools.current_date(nil, %{"format" => unquote(format)})

        assert result.date =~ Regex.compile!(unquote(pattern))
        assert result.format == unquote(format)
        assert result.timezone == "Etc/UTC"
        assert result.day_of_week in @weekdays
        assert result.is_weekend == result.day_of_week in ~w(Saturday Sunday)
      end
    end

    test "defaults to ISO 8601" do
      assert %{format: "iso8601", date: date} = DateTimeTools.current_date(nil, %{})
      assert {:ok, %Date{}} = Date.from_iso8601(date)
    end
  end

  describe "current_time/2" do
    for {format, pattern} <- [
          {"24h", ~S"^\d{2}:\d{2}:\d{2}(\.\d+)?$"},
          {"12h", ~S"^\d{2}:\d{2}:\d{2} (AM|PM)$"},
          {"short", ~S"^\d{2}:\d{2}$"},
          {"no-such-format", ~S"^\d{2}:\d{2}:\d{2}(\.\d+)?$"}
        ] do
      test "format #{format}" do
        result = DateTimeTools.current_time(nil, %{"format" => unquote(format)})

        assert result.time =~ Regex.compile!(unquote(pattern))
        assert result.format == unquote(format)
        assert result.hour in 0..23
        assert result.minute in 0..59
        assert result.second in 0..59
      end
    end
  end

  describe "current_datetime/2" do
    test "iso8601 round-trips to the reported unix timestamp" do
      result = DateTimeTools.current_datetime(nil, %{})

      assert {:ok, parsed, 0} = DateTime.from_iso8601(result.datetime)
      assert DateTime.to_unix(parsed) == result.unix_timestamp
      assert result.date == parsed |> DateTime.to_date() |> Date.to_iso8601()
      assert {:ok, %Time{}} = Time.from_iso8601(result.time)
    end

    test "unix format is the timestamp as a string" do
      result = DateTimeTools.current_datetime(nil, %{"format" => "unix"})
      assert result.datetime == Integer.to_string(result.unix_timestamp)
    end

    test "rfc3339 and human formats" do
      assert DateTimeTools.current_datetime(nil, %{"format" => "rfc3339"}).datetime =~
               ~r/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?Z$/

      assert DateTimeTools.current_datetime(nil, %{"format" => "human"}).datetime =~
               ~r/^[A-Z][a-z]+day, [A-Z][a-z]+ \d{1,2}, \d{4} at \d{2}:\d{2} (AM|PM) UTC$/
    end

    test "an unknown format falls back to iso8601" do
      result = DateTimeTools.current_datetime(nil, %{"format" => "nope"})
      assert {:ok, _, 0} = DateTime.from_iso8601(result.datetime)
    end
  end

  describe "date_difference/2" do
    for {d1, d2, unit, difference, direction} <- [
          {"2024-01-01", "2024-01-31", "days", 30, "future"},
          {"2024-01-31", "2024-01-01", "days", -30, "past"},
          {"2024-01-01", "2024-01-01", "days", 0, "past"},
          {"2024-01-01", "2024-01-15", "weeks", 2.0, "future"},
          {"2024-01-01", "2024-01-11", "weeks", 1.43, "future"},
          {"2024-01-01", "2024-07-01", "months", 5.98, "future"},
          {"2020-01-01", "2024-01-01", "years", 4.0, "future"},
          # 2024 is a leap year: Feb has 29 days
          {"2024-02-01", "2024-03-01", "days", 29, "future"},
          {"2023-02-01", "2023-03-01", "days", 28, "future"},
          {"2024-01-01", "2024-01-31", "fortnights", 30, "future"}
        ] do
      test "#{d1} -> #{d2} in #{unit}" do
        result =
          DateTimeTools.date_difference(nil, %{
            "date1" => unquote(d1),
            "date2" => unquote(d2),
            "unit" => unquote(unit)
          })

        assert result.difference == unquote(difference)
        assert result.direction == unquote(direction)
        assert result.unit == unquote(unit)
        start_date = Date.from_iso8601!(unquote(d1))
        assert result.diff_days == Date.diff(Date.from_iso8601!(unquote(d2)), start_date)
      end
    end

    test "accepts start_date/end_date and defaults the unit to days" do
      result =
        DateTimeTools.date_difference(nil, %{
          "start_date" => "2024-03-01",
          "end_date" => "2024-03-08"
        })

      assert %{difference: 7, unit: "days", date1: "2024-03-01", date2: "2024-03-08"} = result
    end

    test "an unparseable date is reported, not raised" do
      assert %{error: "Invalid date format: " <> _} =
               DateTimeTools.date_difference(nil, %{
                 "date1" => "tomorrow",
                 "date2" => "2024-01-01"
               })

      assert %{error: _} =
               DateTimeTools.date_difference(nil, %{
                 "date1" => "2024-01-01",
                 "date2" => "2024-02-30"
               })
    end
  end

  describe "add_days/2" do
    for {date, days, expected, weekday, weekend?} <- [
          {"2024-01-01", 0, "2024-01-01", "Monday", false},
          {"2024-01-01", 5, "2024-01-06", "Saturday", true},
          {"2024-01-01", -1, "2023-12-31", "Sunday", true},
          {"2024-02-28", 1, "2024-02-29", "Thursday", false},
          {"2023-02-28", 1, "2023-03-01", "Wednesday", false},
          {"2024-12-31", 1, "2025-01-01", "Wednesday", false},
          {"2024-01-01", 366, "2025-01-01", "Wednesday", false}
        ] do
      test "#{date} + #{days}" do
        result = DateTimeTools.add_days(nil, %{"date" => unquote(date), "days" => unquote(days)})

        assert result == %{
                 original_date: unquote(date),
                 days_added: unquote(days),
                 result_date: unquote(expected),
                 result_day_of_week: unquote(weekday),
                 is_weekend: unquote(weekend?)
               }
      end
    end

    test "with no date the base is a valid date and the offset is applied to it" do
      result = DateTimeTools.add_days(nil, %{"days" => 10})

      base = Date.from_iso8601!(result.original_date)
      assert Date.from_iso8601!(result.result_date) == Date.add(base, 10)
    end

    test "an unparseable date falls back to a valid base date" do
      result = DateTimeTools.add_days(nil, %{"date" => "not-a-date"})

      assert result.days_added == 0
      assert result.original_date == result.result_date
      assert {:ok, %Date{}} = Date.from_iso8601(result.original_date)
    end
  end

  describe "is_weekend/2 and day_of_week/2" do
    for {date, name, abbreviation, number, weekend?} <- [
          {"2024-01-01", "Monday", "Mon", 1, false},
          {"2024-01-02", "Tuesday", "Tue", 2, false},
          {"2024-01-03", "Wednesday", "Wed", 3, false},
          {"2024-01-04", "Thursday", "Thu", 4, false},
          {"2024-01-05", "Friday", "Fri", 5, false},
          {"2024-01-06", "Saturday", "Sat", 6, true},
          {"2024-01-07", "Sunday", "Sun", 7, true}
        ] do
      test "#{date} is a #{name}" do
        assert DateTimeTools.is_weekend(nil, %{"date" => unquote(date)}) == %{
                 date: unquote(date),
                 day_of_week: unquote(name),
                 day_number: unquote(number),
                 is_weekend: unquote(weekend?),
                 is_weekday: not unquote(weekend?)
               }

        assert DateTimeTools.day_of_week(nil, %{"date" => unquote(date)}) == %{
                 date: unquote(date),
                 day_of_week: unquote(name),
                 day_abbreviation: unquote(abbreviation),
                 day_number: unquote(number),
                 is_weekend: unquote(weekend?)
               }
      end
    end

    test "both default to a valid date when none, or an invalid one, is given" do
      for args <- [%{}, %{"date" => "garbage"}] do
        weekend = DateTimeTools.is_weekend(nil, args)
        day = DateTimeTools.day_of_week(nil, args)

        assert {:ok, %Date{}} = Date.from_iso8601(weekend.date)
        assert weekend.is_weekend != weekend.is_weekday
        assert day.day_number in 1..7
        assert day.day_of_week in @weekdays
      end
    end
  end

  describe "parse_date/2" do
    for {input, format, parsed, weekday} <- [
          {"2024-03-15", "iso8601", "2024-03-15", "Friday"},
          {"03/15/2024", "us", "2024-03-15", "Friday"},
          {"3/5/2024", "us", "2024-03-05", "Tuesday"},
          {"15/03/2024", "eu", "2024-03-15", "Friday"},
          {"5/3/2024", "eu", "2024-03-05", "Tuesday"},
          {"2024-03-15", "unknown-hint", "2024-03-15", "Friday"}
        ] do
      test "#{input} as #{format}" do
        assert DateTimeTools.parse_date(nil, %{
                 "date_string" => unquote(input),
                 "format" => unquote(format)
               }) == %{
                 original: unquote(input),
                 parsed_date: unquote(parsed),
                 day_of_week: unquote(weekday),
                 success: true
               }
      end
    end

    for {input, format} <- [
          {"15/03/2024", "us"},
          {"03/15/2024", "eu"},
          {"2024-03", "us"},
          {"2024-03", "eu"},
          {"March 15", "iso8601"},
          {"2024-02-30", "iso8601"}
        ] do
      test "#{input} as #{format} fails without raising" do
        result =
          DateTimeTools.parse_date(nil, %{
            "date_string" => unquote(input),
            "format" => unquote(format)
          })

        assert %{success: false, original: unquote(input), error: error} = result
        assert is_binary(error)
      end
    end

    test "accepts the `date` key and defaults the format to iso8601" do
      assert %{success: true, parsed_date: "2024-12-25"} =
               DateTimeTools.parse_date(nil, %{"date" => "2024-12-25"})
    end
  end

  describe "current_week/2" do
    for week_start <- 1..7 do
      test "week starting on day #{week_start} is seven consecutive days containing today" do
        result = DateTimeTools.current_week(nil, %{"week_start" => unquote(week_start)})

        start_date = Date.from_iso8601!(result.week_start)
        end_date = Date.from_iso8601!(result.week_end)
        today = Date.from_iso8601!(result.current_date)

        assert Date.day_of_week(start_date) == unquote(week_start)
        assert Date.diff(end_date, start_date) == 6
        assert Date.compare(start_date, today) in [:lt, :eq]
        assert Date.compare(today, end_date) in [:lt, :eq]

        assert Enum.map(result.days_in_week, & &1.date) ==
                 Enum.map(0..6, &(start_date |> Date.add(&1) |> Date.to_iso8601()))

        assert Enum.count(result.days_in_week, & &1.is_weekend) == 2
        assert Enum.all?(result.days_in_week, &(&1.day_of_week in @weekdays))
      end
    end

    test "defaults to a Monday start" do
      result = DateTimeTools.current_week(nil, %{})
      assert hd(result.days_in_week).day_of_week == "Monday"
    end
  end

  describe "current_month/2" do
    test "is internally consistent" do
      result = DateTimeTools.current_month(nil, %{})

      first = Date.from_iso8601!(result.first_day)
      last = Date.from_iso8601!(result.last_day)
      today = Date.from_iso8601!(result.current_date)

      assert first.day == 1
      assert last.day == result.days_in_month
      assert result.days_in_month == Date.days_in_month(today)
      assert {first.month, first.year} == {result.month_number, result.year}
      assert {last.month, last.year} == {result.month_number, result.year}
      assert result.month == Calendar.strftime(today, "%B")
    end
  end

  describe "timezones" do
    test "an unknown timezone raises rather than silently answering in UTC" do
      for fun <- [:current_date, :current_time, :current_datetime, :current_week, :current_month] do
        assert_raise ArgumentError, fn ->
          apply(DateTimeTools, fun, [nil, %{"timezone" => "Nowhere/Invalid"}])
        end
      end
    end
  end
end
