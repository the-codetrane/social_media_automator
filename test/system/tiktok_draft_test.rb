require "application_system_test_case"

class TikTokDraftTest < ApplicationSystemTestCase
  test "copying the caption of a sent draft" do
    sent = planned_posts(:tiktok_draft_post)
    sent.update!(status: :published, published_at: 1.minute.ago, external_post_id: "v_inbox_001",
                 platform_payload: { "publish_status" => "SEND_TO_USER_INBOX" })
    sign_in_through_form(users(:one))
    visit planned_post_path(sent)

    # Record the write: headless Chrome has no clipboard permission to read back.
    execute_script("navigator.clipboard.writeText = async (text) => { window.copied = text }")
    click_on "Copy caption"

    assert_text "Copied"
    assert_equal "New track, live from the studio\n\n#blues #livemusic", evaluate_script("window.copied")
  end
end
