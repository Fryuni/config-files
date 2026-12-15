_: {
  programs.iamb = {
    enable = true;
    settings = {
      default_profile = "personal";
      profiles.personal = {
        user_id = "@luiz:lferraz.com";
        url = "https://matrix.lferraz.com";
      };
      settings = {
        image_preview.protocol.type = "kitty";
        mouse.enabled = true;
        notifications = {
          enabled = true;
          via = "desktop|bell";
        };
      };
    };
  };
}
