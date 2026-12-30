require "application_system_test_case"

class TikTokHandoffTest < ApplicationSystemTestCase
  test "copying the caption, then marking the post as posted" do
    sign_in_through_form(users(:one))
    visit planned_post_path(planned_posts(:tiktok_draft_post))

    # Record the write: headless Chrome has no clipboard permission to read back.
    execute_script("navigator.clipboard.writeText = async (text) => { window.copied = text }")
    click_on "Copy caption"
    assert_text "Copied"
    assert_equal "New track, live from the studio\n\n#blues #livemusic", evaluate_script("window.copied")

    page.save_screenshot(ENV["SHOT"]) if ENV["SHOT"]
    click_on "Mark as posted"
    assert_text "Marked as posted to TikTok."
    assert_no_button "Mark as posted"
  end
end
