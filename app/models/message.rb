class Message < ApplicationRecord
  # Broadcasts its own messages below, so RubyLLM's Turbo broadcasts stay off.
  acts_as_message broadcasts: false

  # User messages arrive via Chat#add_message → broadcast on create.
  # Assistant messages are first persisted empty by RubyLLM, then updated with
  # the completed response → broadcast on the content update.
  after_create_commit :broadcast_new_message,        if: :user_message?
  after_update_commit :broadcast_assistant_response, if: :assistant_response_completed?

  private

  def user_message?
    role.to_s == "user"
  end

  def assistant_response_completed?
    role.to_s == "assistant" && content.present? && saved_change_to_content?
  end

  def broadcast_new_message
    broadcast_remove_to stream_name, target: "chat-empty"
    broadcast_append_to stream_name,
                        target: "chat-messages",
                        partial: "chats/message",
                        locals: { message: self }
  end

  def broadcast_assistant_response
    broadcast_remove_to stream_name, target: "thinking"
    broadcast_append_to stream_name,
                        target: "chat-messages",
                        partial: "chats/message",
                        locals: { message: self }
    # Text that comes with tool calls is a preamble: the agent is still working, so put the
    # indicator back under it. RubyLLM saves the calls in the same transaction as the
    # content, so they exist by the time this runs.
    broadcast_thinking if ruby_llm_tool_calls.exists?
  end

  def broadcast_thinking
    broadcast_append_to stream_name, target: "chat-messages", partial: "chats/thinking"
  end

  def stream_name
    "chat_#{chat_id}"
  end
end
