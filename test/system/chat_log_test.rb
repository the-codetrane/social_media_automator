require "application_system_test_case"

class ChatLogTest < ApplicationSystemTestCase
  setup do
    @user = users(:one)
    @chat = chats(:chat_with_messages)
    @chat.update!(user: @user)
  end

  # Turbo Streams aren't replayed, so a reply broadcast while the socket was down never
  # arrives. The page fetches the log again each time its stream subscribes.
  test "a reply saved while the stream was down appears once it reconnects" do
    sign_in_through_form(@user)
    visit chat_path(chat_id: @chat.id)
    assert_selector "turbo-cable-stream-source[connected]", visible: :all, wait: 10
    assert_text "Hi! How can I help?"

    # Saved without callbacks, so nothing is broadcast: the page can only learn of it by resyncing.
    Message.insert!({ chat_id: @chat.id, role: "assistant", content: "Missed while you were away" })
    assert_no_text "Missed while you were away"

    page.execute_script(<<~JS)
      const source = document.querySelector("turbo-cable-stream-source")
      source.removeAttribute("connected")
      source.setAttribute("connected", "")
    JS

    assert_text "Missed while you were away"
    assert_selector "#chat-messages > div", count: 3
  end
end
