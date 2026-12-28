# frozen_string_literal: true

require "test_helper"

class ChatsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @user = users(:one)
  end

  # ---------------------------------------------------------------------------
  # Auth gates
  # ---------------------------------------------------------------------------

  test "GET /chat redirects when not signed in" do
    get chat_path
    assert_redirected_to new_session_path
  end

  test "POST /chat/messages redirects when not signed in" do
    post chat_messages_path, params: { content: "hi" }
    assert_redirected_to new_session_path
  end

  test "GET /chat/messages redirects when not signed in" do
    get chat_messages_path
    assert_redirected_to new_session_path
  end

  test "DELETE /chat redirects when not signed in" do
    delete destroy_chat_path
    assert_redirected_to new_session_path
  end

  # ---------------------------------------------------------------------------
  # GET /chat
  # ---------------------------------------------------------------------------

  test "GET /chat renders the chat UI" do
    sign_in_as(@user)
    get chat_path
    assert_response :success
    assert_select "h1", text: "Chat"
    assert_select "form[action=?]", chat_messages_path
    assert_select "form[action=?]", destroy_chat_path
    assert_select "#chat-messages"
  end

  test "GET /chat creates a new chat when none is in the session" do
    sign_in_as(@user)
    assert_difference "Chat.count", 1 do
      get chat_path
    end
    assert_response :success
    assert_not_nil session[:chat_id]
  end

  test "GET /chat reuses the chat already tracked in the session" do
    sign_in_as(@user)
    get chat_path
    existing_chat_id = session[:chat_id]

    assert_no_difference "Chat.count" do
      get chat_path
    end
    assert_equal existing_chat_id, session[:chat_id]
  end

  test "GET /chat renders existing messages for the session chat" do
    sign_in_as(@user)
    # Seed a chat then attach a message before re-visiting.
    get chat_path
    chat = Chat.find(session[:chat_id])
    chat.messages.create!(role: "user", content: "Earlier message")

    get chat_path
    assert_response :success
    assert_match "Earlier message", response.body
  end

  test "GET /chat subscribes to the chat's turbo stream" do
    sign_in_as(@user)
    get chat_path
    assert_select "turbo-cable-stream-source"
  end

  test "GET /chat resumes the user's newest chat when the session has lost track of it" do
    sign_in_as(@user)
    chats(:empty_chat).update!(user: @user)
    newest = chats(:chat_with_messages)
    newest.update!(user: @user)

    assert_no_difference "Chat.count" do
      get chat_path
    end
    assert_equal newest.id, session[:chat_id]
    assert_match "Hi! How can I help?", response.body
  end

  test "GET /chat never resumes another user's chat" do
    sign_in_as(@user)
    chats(:chat_with_messages).update!(user: users(:two))

    get chat_path(chat_id: chats(:chat_with_messages).id)

    assert_not_equal chats(:chat_with_messages).id, session[:chat_id]
    assert_no_match "Hi! How can I help?", response.body
  end

  test "GET /chat shows the conversation, not system prompts, tool results or tool-only turns" do
    sign_in_as(@user)
    chat = chats(:chat_with_messages)
    chat.update!(user: @user)
    chat.messages.create!(role: "system", content: "SYSTEM PROMPT TEXT")
    tool_turn = chat.messages.create!(role: "assistant", content: "")
    call = tool_turn.ruby_llm_tool_calls.create!(tool_call_id: "toolu_1", name: "list_planned_posts", arguments: {})
    call.update!(result: chat.messages.create!(role: "tool", content: "TOOL RESULT PAYLOAD"))

    get chat_path(chat_id: chat.id)

    assert_select "#chat-messages > div", 2
    assert_no_match "SYSTEM PROMPT TEXT", response.body
    assert_no_match "TOOL RESULT PAYLOAD", response.body
  end

  test "GET /chat forms all name the chat the page shows" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id].to_s

    assert_select "#chat-form input[name=chat_id][value=?]", chat_id
    assert_select "form[action=?] input[name=chat_id][value=?]", destroy_chat_path, chat_id
    assert_select "form[action=?] input[name=chat_id][value=?]", chat_model_path, chat_id
    assert_select "[data-chat-sync-url-value=?]", chat_messages_path(chat_id: chat_id)
  end

  # ---------------------------------------------------------------------------
  # GET /chat/messages — resync after missed broadcasts
  # ---------------------------------------------------------------------------

  test "GET /chat/messages returns the current log as a turbo stream update" do
    sign_in_as(@user)
    chat = chats(:chat_with_messages)
    chat.update!(user: @user)

    get chat_messages_path(chat_id: chat.id), headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match %r{<turbo-stream action="update" target="chat-messages">}, response.body
    assert_match "Hello there", response.body
    assert_match "Hi! How can I help?", response.body
    assert_no_match %r{id="thinking"}, response.body
  end

  test "GET /chat/messages keeps the thinking indicator while a reply is still owed" do
    sign_in_as(@user)
    chat = chats(:chat_with_messages)
    chat.update!(user: @user)
    chat.messages.create!(role: "user", content: "One more thing")

    get chat_messages_path(chat_id: chat.id, thinking: 1), headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_match %r{id="thinking"}, response.body
  end

  test "GET /chat/messages drops the thinking indicator once the reply has landed" do
    sign_in_as(@user)
    chat = chats(:chat_with_messages)
    chat.update!(user: @user)

    get chat_messages_path(chat_id: chat.id, thinking: 1), headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_no_match %r{id="thinking"}, response.body
  end

  test "GET /chat/messages reloads the page when the chat it shows is gone" do
    sign_in_as(@user)
    get chat_path
    gone = session[:chat_id]
    delete destroy_chat_path, params: { chat_id: gone }

    get chat_messages_path(chat_id: gone), headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_match %r{<turbo-stream action="refresh"}, response.body
  end

  # ---------------------------------------------------------------------------
  # POST /chat/messages
  # ---------------------------------------------------------------------------

  test "create_message persists the user message" do
    sign_in_as(@user)
    get chat_path
    chat = Chat.find(session[:chat_id])

    assert_difference -> { chat.messages.where(role: "user").count }, 1 do
      post chat_messages_path, params: { content: "What's the weather?" }
    end

    last = chat.messages.where(role: "user").order(:id).last
    assert_equal "What's the weather?", last.content
  end

  test "create_message strips and validates content" do
    sign_in_as(@user)
    get chat_path

    assert_no_difference "Message.count" do
      post chat_messages_path, params: { content: "   " }
    end
    assert_redirected_to chat_path
    assert_match(/blank/i, flash[:alert])
  end

  test "create_message enqueues a ChatCompletionJob with the chat id" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]

    assert_enqueued_with(job: ChatCompletionJob, args: [ chat_id ]) do
      post chat_messages_path, params: { content: "Generate a haiku" }
    end
  end

  test "create_message responds with a turbo_stream that resets the form" do
    sign_in_as(@user)
    get chat_path

    post chat_messages_path,
         params:  { content: "ping" },
         headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match %r{\Atext/vnd\.turbo-stream\.html}, response.media_type
    assert_match %r{<turbo-stream\s+action="replace"\s+target="chat-form">}, response.body
  end

  test "create_message falls back to a redirect for plain HTML requests" do
    sign_in_as(@user)
    get chat_path
    post chat_messages_path, params: { content: "ping" }
    assert_redirected_to chat_path
  end

  # ---------------------------------------------------------------------------
  # POST /chat/messages — context rollover
  # ---------------------------------------------------------------------------

  test "create_message posts into the chat the page shows, not the one the session last saw" do
    sign_in_as(@user)
    shown = chats(:chat_with_messages)
    shown.update!(user: @user)
    other = chats(:empty_chat)
    other.update!(user: @user)
    get chat_path(chat_id: other.id)

    assert_difference -> { shown.messages.where(role: "user").count }, 1 do
      post chat_messages_path, params: { content: "from the first tab", chat_id: shown.id },
                               headers: { "Accept" => "text/vnd.turbo-stream.html" }
    end
    assert_equal 0, other.messages.where(role: "user").count
    assert_equal shown.id, session[:chat_id]
    assert_response :success
  end

  test "create_message never posts into another user's chat" do
    sign_in_as(@user)
    theirs = chats(:chat_with_messages)
    theirs.update!(user: users(:two))

    assert_no_difference -> { theirs.messages.count } do
      post chat_messages_path, params: { content: "hello?", chat_id: theirs.id }
    end
  end

  test "create_message reloads the page when the chat it shows was cleared elsewhere" do
    sign_in_as(@user)
    get chat_path
    gone = session[:chat_id]
    delete destroy_chat_path, params: { chat_id: gone }

    post chat_messages_path, params: { content: "still there?", chat_id: gone },
                             headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_redirected_to chat_path
    assert_response :see_other
    assert_equal "still there?", Chat.find(session[:chat_id]).messages.where(role: "user").last.content
  end

  # The page stays subscribed to the old chat's stream, so the turbo_stream response used
  # to leave the message, the thinking indicator and the reply all invisible.
  test "create_message reloads the page when the context rolls over to a new chat" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]
    record_context(Chat.find(chat_id), input_tokens: ChatsController::MAX_CONTEXT_TOKENS)

    post chat_messages_path, params: { content: "keep going", chat_id: chat_id },
                             headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_redirected_to chat_path
    assert_response :see_other
    assert_equal "keep going", Chat.find(session[:chat_id]).messages.where(role: "user").last.content
  end

  test "create_message rolls to a new chat once the context grows too large" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]
    record_context(Chat.find(chat_id), input_tokens: ChatsController::MAX_CONTEXT_TOKENS)

    post chat_messages_path, params: { content: "keep going" }

    assert_not_equal chat_id, session[:chat_id]
    assert_match(/new conversation/i, flash[:notice])
  end

  test "create_message counts cache write tokens toward the context size" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]
    record_context(Chat.find(chat_id),
                   input_tokens: 10,
                   cache_write_tokens: ChatsController::MAX_CONTEXT_TOKENS)

    post chat_messages_path, params: { content: "keep going" }

    assert_not_equal chat_id, session[:chat_id]
  end

  test "create_message stays on the same chat while the context is small" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]
    record_context(Chat.find(chat_id), input_tokens: 100, cache_read_tokens: 100, cache_write_tokens: 100)

    post chat_messages_path, params: { content: "keep going" }

    assert_equal chat_id, session[:chat_id]
  end

  # ---------------------------------------------------------------------------
  # POST /chat/messages — image attachment
  # ---------------------------------------------------------------------------

  test "create_message with an image creates a MediaAsset and attaches it to the message" do
    sign_in_as(@user)
    get chat_path
    chat = Chat.find(session[:chat_id])

    image = fixture_file_upload(
      Rails.root.join("test/fixtures/files/test_image.png"),
      "image/png"
    )

    assert_difference [ "MediaAsset.count", -> { chat.messages.where(role: "user").count } ], 1 do
      post chat_messages_path, params: { content: "What do you see?", attachment: image }
    end

    asset = MediaAsset.order(:id).last
    assert asset.image?
    assert asset.processed?
    assert asset.file.attached?

    message = chat.messages.where(role: "user").order(:id).last
    assert_equal "What do you see?", message.content
    assert message.attachments.attached?
  end

  test "create_message with image sets correct metadata on the MediaAsset" do
    sign_in_as(@user)
    get chat_path

    image = fixture_file_upload(
      Rails.root.join("test/fixtures/files/test_image.png"),
      "image/png"
    )

    post chat_messages_path, params: { content: "Describe this", attachment: image }

    asset = MediaAsset.order(:id).last
    assert_equal "image/png", asset.mime_type
    assert_not_nil asset.external_id
    assert_not_nil asset.first_seen_at
  end

  test "create_message with image still enqueues ChatCompletionJob" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]

    image = fixture_file_upload(
      Rails.root.join("test/fixtures/files/test_image.png"),
      "image/png"
    )

    assert_enqueued_with(job: ChatCompletionJob, args: [ chat_id ]) do
      post chat_messages_path, params: { content: "Look at this", attachment: image }
    end
  end

  test "create_message with blank content and image rejects the request" do
    sign_in_as(@user)
    get chat_path

    image = fixture_file_upload(
      Rails.root.join("test/fixtures/files/test_image.png"),
      "image/png"
    )

    assert_no_difference [ "Message.count", "MediaAsset.count" ] do
      post chat_messages_path, params: { content: "   ", attachment: image }
    end
    assert_redirected_to chat_path
    assert_match(/blank/i, flash[:alert])
  end

  test "create_message with image responds with turbo_stream" do
    sign_in_as(@user)
    get chat_path

    image = fixture_file_upload(
      Rails.root.join("test/fixtures/files/test_image.png"),
      "image/png"
    )

    post chat_messages_path,
         params:  { content: "What's in this image?", attachment: image },
         headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match %r{\Atext/vnd\.turbo-stream\.html}, response.media_type
    assert_match %r{<turbo-stream\s+action="replace"\s+target="chat-form">}, response.body
  end

  # ---------------------------------------------------------------------------
  # GET /chat — form structure
  # ---------------------------------------------------------------------------

  test "GET /chat renders the file input for image attachments" do
    sign_in_as(@user)
    get chat_path
    assert_select "input[type=file][name=attachment][accept='image/*']"
  end

  test "GET /chat renders the form with multipart encoding" do
    sign_in_as(@user)
    get chat_path
    assert_select "form[enctype='multipart/form-data'][action=?]", chat_messages_path
  end

  # ---------------------------------------------------------------------------
  # DELETE /chat
  # ---------------------------------------------------------------------------

  test "destroy deletes the current chat and starts a fresh one in the session" do
    sign_in_as(@user)
    get chat_path
    chat_id = session[:chat_id]

    delete destroy_chat_path

    assert_nil Chat.find_by(id: chat_id)
    fresh = Chat.find(session[:chat_id])
    assert_equal @user, fresh.user
    assert_empty fresh.messages.where(role: %w[user assistant])
    assert_redirected_to chat_path
    assert_match(/cleared/i, flash[:notice])
  end

  test "destroy cascades to the chat's messages" do
    sign_in_as(@user)
    get chat_path
    chat = Chat.find(session[:chat_id])
    message_count = chat.messages.count
    chat.messages.create!(role: "user", content: "to be removed")

    assert_difference -> { Message.where(chat_id: chat.id).count }, -(message_count + 1) do
      delete destroy_chat_path
    end
  end

  test "destroy clears the chat the page shows, even if the session moved on" do
    sign_in_as(@user)
    shown = chats(:chat_with_messages)
    shown.update!(user: @user)
    other = chats(:empty_chat)
    other.update!(user: @user)
    get chat_path(chat_id: other.id)

    delete destroy_chat_path, params: { chat_id: shown.id }

    assert_nil Chat.find_by(id: shown.id)
    assert Chat.exists?(other.id)
  end

  test "destroy followed by GET /chat starts a fresh chat" do
    sign_in_as(@user)
    get chat_path
    original = session[:chat_id]

    delete destroy_chat_path
    get chat_path
    assert_not_equal original, session[:chat_id]
  end

  # ---------------------------------------------------------------------------
  # POST /chat/model
  # ---------------------------------------------------------------------------

  %w[claude-sonnet-5 claude-opus-5].each do |model_id|
    test "select_model switches the chat to #{model_id}" do
      sign_in_as(@user)
      get chat_path

      post chat_model_path, params: { model_id: model_id }

      assert_redirected_to chat_path
      assert_equal model_id, Chat.find(session[:chat_id]).model.model_id
    end
  end

  test "select_model rejects a model that isn't in the menu" do
    sign_in_as(@user)
    get chat_path
    original = Chat.find(session[:chat_id]).model&.model_id

    post chat_model_path, params: { model_id: "claude-not-a-model" }

    assert_redirected_to chat_path
    assert_equal "Unknown model.", flash[:alert]
    assert_equal original, Chat.find(session[:chat_id]).model&.model_id
  end

  # ---------------------------------------------------------------------------
  # Local model server (LocalLlm)
  # ---------------------------------------------------------------------------

  test "GET /chat offers only the local model while LocalLlm is on" do
    sign_in_as(@user)

    LocalLlm.stub(:enabled?, true) { get chat_path }

    assert_response :success
    assert_select "button", text: /Local Qwen/
    assert_select "button", text: /Claude Sonnet 5/, count: 0
  end

  test "GET /chat moves an existing Claude chat onto the local model when LocalLlm is on" do
    sign_in_as(@user)
    get chat_path
    assert_equal "claude-sonnet-5", Chat.find(session[:chat_id]).model.model_id

    LocalLlm.stub(:enabled?, true) { get chat_path }

    assert_equal LocalLlm.model_id, Chat.find(session[:chat_id]).model.model_id
  end

  test "GET /chat moves a local chat back to the preferred Claude model when LocalLlm is off" do
    sign_in_as(@user)
    get chat_path
    post chat_model_path, params: { model_id: "claude-opus-5" }
    LocalLlm.stub(:enabled?, true) { get chat_path }

    get chat_path

    assert_equal "claude-opus-5", Chat.find(session[:chat_id]).model.model_id
  end

  test "select_model rejects Claude models while LocalLlm is on" do
    sign_in_as(@user)

    LocalLlm.stub(:enabled?, true) do
      get chat_path
      post chat_model_path, params: { model_id: "claude-sonnet-5" }
    end

    assert_equal "Unknown model.", flash[:alert]
    assert_equal LocalLlm.model_id, Chat.find(session[:chat_id]).model.model_id
  end

  private

  # Stand in for a provider response so the controller can read a context size back.
  def record_context(chat, input_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0)
    message = chat.messages.create!(role: "assistant", content: "ok")
    chat.ruby_llm_usages.create!(
      message: message,
      operation: "chat",
      status: "succeeded",
      provider: "anthropic",
      model: "claude-sonnet-4-6",
      input_tokens: input_tokens,
      cache_read_tokens: cache_read_tokens,
      cache_write_tokens: cache_write_tokens
    )
  end
end
