# typed: true
# frozen_string_literal: true

module Api
  module V1
    class SessionsController < Devise::SessionsController
      respond_to :json
      protect_from_forgery with: :null_session

      private

      def respond_with(resource, _opts = {})
        if resource.persisted?
          Current.user_id = resource.id
          AuditLogger.event("auth.sign_in_success", method: "password")
        elsif action_name == "create"
          # full_messagesにはユーザー入力（メールアドレスなど）が混ざり得るので、
          # 監査ログには属性名のみ落としてPII漏洩を避ける。
          AuditLogger.event("auth.sign_in_failure", reasons: resource.errors.attribute_names.first(3))
        end

        render json: { user: user_payload(resource), token: request.env["warden-jwt_auth.token"] }, status: :ok
      end

      def respond_to_on_destroy(*)
        if request.headers["Authorization"].present? && !unverifiable_token?
          # Deviseはサインアウト済みと判断すると、共通のbefore_actionより先にここへ来る。
          Current.request_id = request.request_id
          Current.user_id = token_user_id
          AuditLogger.event("auth.sign_out")
          head :no_content
        else
          # 検証できないトークンを残すと、後段のRevocationManagerが失効処理で例外を出し500になる。
          request.delete_header("HTTP_AUTHORIZATION")
          head :unauthorized
        end
      end

      # current_userで調べると、サインアウトの応答がセッションのCookieを新しく出す。
      def token_user_id
        token = Warden::JWTAuth::HeaderParser.from_env(request.env)
        Warden::JWTAuth::UserDecoder.new.call(token, :user, nil).id if token
      rescue JWT::DecodeError
        nil
      end

      def unverifiable_token?
        token = Warden::JWTAuth::HeaderParser.from_env(request.env)
        Warden::JWTAuth::TokenDecoder.new.call(token) if token
        false
      rescue JWT::ExpiredSignature
        false
      rescue JWT::DecodeError
        true
      end

      def user_payload(user)
        { id: user.id, email: user.email, name: user.name }
      end
    end
  end
end
