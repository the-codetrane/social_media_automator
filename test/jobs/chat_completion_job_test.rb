# frozen_string_literal: true

require "test_helper"

class ChatCompletionJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @chat = chats(:chat_with_messages)
  end

  # ---------------------------------------------------------------------------
  # Happy path
  # ---------------------------------------------------------------------------

  test "perform calls complete on the agent-configured chat" do
    completed = false

    stub_chat = Object.new
    stub_chat.define_singleton_method(:user) { nil }

    agent_chat = Object.new
    agent_chat.define_singleton_method(:complete) { completed = true }

    Chat.stub(:find, ->(_id) { stub_chat }) do
      SocialMediaPostAgent.stub(:find, ->(_id, **_kwargs) { agent_chat }) do
        ChatCompletionJob.perform_now(@chat.id)
      end
    end

    assert completed, "expected complete to be invoked on the agent-configured chat"
  end

  test "perform enqueues on the default queue" do
    assert_enqueued_with(job: ChatCompletionJob, queue: "default") do
      ChatCompletionJob.perform_later(@chat.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Error handling
  # ---------------------------------------------------------------------------

  test "perform broadcasts an error and removes thinking on RubyLLM::Error" do
    broadcasts = []

    stub_chat = Object.new
    stub_chat.define_singleton_method(:user) { nil }

    error_agent_chat = Object.new
    error_agent_chat.define_singleton_method(:complete) { raise RubyLLM::Error, "boom" }

    appended = ->(stream, **kwargs) { broadcasts << [ :append, stream, kwargs ] }
    removed  = ->(stream, **kwargs) { broadcasts << [ :remove, stream, kwargs ] }

    Chat.stub(:find, ->(_id) { stub_chat }) do
      SocialMediaPostAgent.stub(:find, ->(_id, **_kwargs) { error_agent_chat }) do
        Turbo::StreamsChannel.stub(:broadcast_append_to, appended) do
          Turbo::StreamsChannel.stub(:broadcast_remove_to, removed) do
            assert_nothing_raised do
              ChatCompletionJob.perform_now(@chat.id)
            end
          end
        end
      end
    end

    stream = "chat_#{@chat.id}"
    remove_event = broadcasts.find { |type, s, _| type == :remove && s == stream }
    append_event = broadcasts.find { |type, s, kw| type == :append && s == stream && kw[:partial] == "chats/error" }

    assert remove_event, "expected thinking indicator to be removed"
    assert_equal "thinking", remove_event.last[:target]

    assert append_event, "expected error message to be appended"
    assert_equal "chat-messages", append_event.last[:target]
    assert_equal "chats/error",   append_event.last[:partial]
    assert_equal "boom",          append_event.last.dig(:locals, :message)
  end

  test "perform shows the thinking indicator when it starts" do
    broadcasts = []
    agent_chat = Object.new
    agent_chat.define_singleton_method(:complete) { }

    SocialMediaPostAgent.stub(:find, ->(_id, **_kwargs) { agent_chat }) do
      Turbo::StreamsChannel.stub(:broadcast_append_to, ->(stream, **kw) { broadcasts << [ stream, kw ] }) do
        ChatCompletionJob.perform_now(@chat.id)
      end
    end

    assert_includes broadcasts, [ "chat_#{@chat.id}", { target: "chat-messages", partial: "chats/thinking" } ]
  end

  # A second job for the same chat used to run alongside the first, and its repair pass
  # deleted the first one's in-flight assistant message.
  test "completions for one chat run one at a time, other chats are not held up" do
    same_chat = [ ChatCompletionJob.new(@chat.id), ChatCompletionJob.new(@chat.id) ]
    other_chat = ChatCompletionJob.new(chats(:empty_chat).id)

    assert_equal 1, ChatCompletionJob.concurrency_limit
    assert_equal same_chat.first.concurrency_key, same_chat.last.concurrency_key
    assert_not_equal same_chat.first.concurrency_key, other_chat.concurrency_key
  end

  # ---------------------------------------------------------------------------
  # History repair
  #
  # Parallel tool turns used to be deleted here, throwing away completed work,
  # because the split-message format was rejected by Anthropic. The payload patch
  # now merges those results, so complete turns must survive untouched.
  # ---------------------------------------------------------------------------

  # Builds an assistant turn with `call_count` tool calls and `result_count` results.
  def build_tool_turn(chat, call_count:, result_count:)
    assistant = chat.messages.create!(role: "assistant", content: "working on it")

    calls = Array.new(call_count) do |i|
      assistant.ruby_llm_tool_calls.create!(
        tool_call_id: "toolu_#{SecureRandom.hex(6)}_#{i}",
        name: "search_media_assets",
        arguments: { q: i }
      )
    end

    calls.first(result_count).each_with_index do |call, i|
      call.update!(result: chat.messages.create!(role: "tool", content: "result #{i}"))
    end

    assistant
  end

  def run_repair(chat)
    ChatCompletionJob.new.send(:repair_orphaned_tool_messages, chat)
  end

  test "repair keeps a complete parallel tool turn intact" do
    chat = chats(:empty_chat)
    assistant = build_tool_turn(chat, call_count: 3, result_count: 3)

    run_repair(chat)

    assert Message.exists?(assistant.id), "a complete parallel turn must not be deleted"
    assert_equal 3, assistant.reload.tool_results.size
  end

  test "repair still removes an incomplete tool turn" do
    chat = chats(:empty_chat)
    assistant = build_tool_turn(chat, call_count: 3, result_count: 2)

    run_repair(chat)

    assert_not Message.exists?(assistant.id), "a turn missing results would be rejected by the API"
  end

  test "repair still removes an empty assistant placeholder" do
    chat = chats(:empty_chat)
    orphan = chat.messages.create!(role: "assistant", content: "")

    run_repair(chat)

    assert_not Message.exists?(orphan.id)
  end

  test "repair leaves a normal single-tool turn alone" do
    chat = chats(:empty_chat)
    assistant = build_tool_turn(chat, call_count: 1, result_count: 1)

    run_repair(chat)

    assert Message.exists?(assistant.id)
  end
end
