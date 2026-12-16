import React, { useState } from "react";
import { SafeAreaView, Text, View, Pressable } from "react-native";

export default function App() {
  const [status, setStatus] = useState("ready");
  return (
    <SafeAreaView style={{ flex: 1, justifyContent: "center", alignItems: "center" }}>
      <View>
        <Text style={{ fontSize: 20, fontWeight: "600" }}>Vulpi Mobile Benchmark</Text>
        <Text testID="status">{status}</Text>
        <Pressable onPress={() => setStatus("pong")}>
          <Text>Ping</Text>
        </Pressable>
      </View>
    </SafeAreaView>
  );
}
