# typed: true
# frozen_string_literal: true

module Api
  module V1
    class SessionsController < Devise::SessionsController
      respond_to :json
      protect_from_forgery with: :null_session

      def create
        # superのauthenticate!は失敗するとここへ戻らずに401を返す。
        unless warden.authenticate(auth_options)
          AuditLogger.event("auth.sign_in_failure", reasons: [warden.message].grep(Symbol))
        end
        super
      end

      private

      def respond_with(resource, _opts = {})
        if resource.persisted?
          Current.user_id = resource.id
          AuditLogger.event("auth.sign_in_success", method: "password")
        end

        render json: { user: user_payload(resource), token: request.env["warden-jwt_auth.token"] }, status: :ok
      end

      def respond_to_on_destroy(*)
        token = Warden::JWTAuth::HeaderParser.from_env(request.env)
        # 後段のRevocationManagerは、末尾が.jsonの経路では失効させず、検証できないトークンでは例外を出す。
        # 失効はここで済ませ、RevocationManagerにはトークンを渡さない。
        request.delete_header("HTTP_AUTHORIZATION")
        return head :unauthorized unless token && revoke(token)

        # Deviseはサインアウト済みと判断すると、共通のbefore_actionより先にここへ来る。
        Current.request_id = request.request_id
        AuditLogger.event("auth.sign_out")
        head :no_content
      end

      # 期限切れのトークンはすでに使えないので、サインアウト済みとして扱う。
      def revoke(token)
        Current.user_id = Warden::JWTAuth::TokenDecoder.new.call(token)["sub"].to_i
        Warden::JWTAuth::TokenRevoker.new.call(token)
        true
      rescue JWT::ExpiredSignature
        true
      rescue JWT::DecodeError
        false
      end

      def user_payload(user)
        { id: user.id, email: user.email, name: user.name }
      end
    end
  end
end
