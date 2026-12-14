require "test_helper"

class Admin::UsersControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:admin)
    @user = users(:two)
  end

  test "destroy deletes a user who has chats, along with their chats and messages" do
    chat = chats(:chat_with_messages)
    chat.update!(user: @user)
    sign_in_as(@admin)

    assert_difference -> { User.count } => -1, -> { Chat.count } => -1, -> { Message.count } => -chat.messages.count do
      delete admin_user_path(@user)
    end

    assert_redirected_to admin_users_path
    assert_equal "User deleted.", flash[:notice]
  end

  test "destroy refuses to delete the signed-in admin" do
    sign_in_as(@admin)

    assert_no_difference -> { User.count } do
      delete admin_user_path(@admin)
    end

    assert_redirected_to admin_users_path
  end
end
