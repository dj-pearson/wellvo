import java.util.List;
import java.util.function.Function;
import java.util.stream.Collectors;

/** What a real release build can't do without. Used by app/build.gradle.kts. */
public final class ReleaseConfig {

    public static final String PLACEHOLDER_SUPABASE_URL = "https://your-project.supabase.co";
    public static final String PLACEHOLDER_SUPABASE_ANON_KEY = "your-anon-key";

    public static final List<String> REQUIRED = List.of(
        "KEYSTORE_PATH", "KEYSTORE_PASSWORD", "KEY_ALIAS", "KEY_PASSWORD",
        "SUPABASE_URL", "SUPABASE_ANON_KEY"
    );

    private ReleaseConfig() {}

    /** Names of the required values that are absent, blank or still a placeholder. */
    public static List<String> missing(Function<String, String> lookup) {
        return REQUIRED.stream().filter(name -> {
            String value = lookup.apply(name);
            return value == null || value.isBlank()
                || value.equals(PLACEHOLDER_SUPABASE_URL) || value.equals(PLACEHOLDER_SUPABASE_ANON_KEY);
        }).collect(Collectors.toList());
    }

    /** Why the release can't be packaged, or null when it can. Names only, never values. */
    public static String problem(List<String> missing, boolean testRelease) {
        if (missing.isEmpty() || testRelease) return null;
        return "Release build is missing " + String.join(", ", missing)
            + ". Set them as Gradle properties or environment variables (android/RELEASE.md)."
            + " For a debug-signed build to test with, add -PtestRelease=true.";
    }
}
